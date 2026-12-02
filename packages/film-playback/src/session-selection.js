import { randomUUID } from 'node:crypto';
import { isDeepStrictEqual } from 'node:util';
import { compareCandidates } from './policy.js';
import { providerFamily } from './rules.js';
import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';
import { clone, codeOf, fail, fields, identity, isIdentifier, object, requireValue, text } from './identity.js';
import { cancelled, manualIdentity, replaceLine, samePlayIntent } from './session-helpers.js';

function sourceLabel(candidate) {
  const site = text(candidate?.source?.name) || text(candidate?.source?.key);
  const line = text(candidate?.lineLabel);
  return site && line && line !== site ? `${site} · ${line}` : site || line;
}

function episodeLabel(intent, candidate) {
  const season = candidate?.season ?? intent?.season;
  const episode = candidate?.episode ?? intent?.episode;
  if (episode > 0) return season > 1 ? `第${season}季 第${String(episode).padStart(2, '0')}集`
    : `第${String(episode).padStart(2, '0')}集`;
  return text(candidate?.fileName ?? candidate?.name);
}

function isUnexpandedHostedShare(candidate) {
  return Boolean(candidate?.share && parseShare(candidate.playId) !== null);
}

export function createSessionSelection(ctx) {
  const { data, library, streamCleaner, debug } = ctx;

  async function expandResultLines(session, result, detail, generation, preferredLineId = null) {
    const indices = detail.lines.map((_, idx) => idx);
    if (preferredLineId !== null && preferredLineId !== undefined) {
      indices.sort((a, b) =>
        Number(detail.lines[b]?.id === preferredLineId) - Number(detail.lines[a]?.id === preferredLineId));
    }
    for (const index of indices) {
      if (!ctx.valid(session, generation)) return false;
      const line = result.baseDetail?.lines[index] ?? detail.lines[index];
      if (!line) continue;
      if (session.playIntent.sourceFilter?.lineId !== undefined && line.id !== session.playIntent.sourceFilter.lineId) {
        continue;
      }
      // Pre-filter blocked lines BEFORE issuing pan-list expand I/O!
      if (ctx.candidates.isLineBlocked(session, result.source.key, result.source.detailId, line.id)) {
        continue;
      }
      if (session.constraint.action === 'pan' && providerFamily(line.provider) &&
          providerFamily(line.provider) !== providerFamily(session.constraint.provider)) {
        continue;
      }
      if (line.expanded || !line.episodes.some(item =>
        item.share && parseShare(item.playId) !== null)) {
        continue;
      }
      try {
        const expanded = await ctx.runIO(session, generation, result.source, {
          accountProviders: line.episodes.map(item => item.share?.provider ?? item.provider ?? line.provider),
        }, () => data.expand(result.source, line, { canSchedule: () => ctx.valid(session, generation) }));
        if (!ctx.valid(session, generation)) return false;
        const currentIndex = detail.lines.findIndex(value => value.id === line.id);
        if (currentIndex < 0) continue;
        detail = replaceLine(result, detail, currentIndex, expanded);
        await ctx.candidates.ensureRecognized(session, result, 'playback');
        if (!ctx.valid(session, generation)) return false;
        ctx.publish(session);
        if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return true;
      } catch (error) {
        if (ctx.valid(session, generation)) {
          result.error = session.selectionError = codeOf(error);
          ctx.publish(session);
        }
      }
    }
    return false;
  }

  async function installResolved(session, candidate, descriptor, play, generation, {
    explicit = false, position, paused,
  } = {}) {
    if (!ctx.valid(session, generation)) return false;
    // Update session affinity so subsequent episodes prefer the same (source, line) seamlessly!
    session.affinity = {
      sourceKey: candidate.source.key,
      detailId: candidate.detailId ?? candidate.source.detailId,
      lineId: candidate.lineId,
    };
    session.currentSource = { ...session.affinity };
    if (candidate.episode !== undefined && candidate.episode > 0 && session.kind === 'tv') {
      session.playIntent = {
        ...session.playIntent,
        kind: 'tv',
        season: candidate.season ?? session.playIntent.season ?? 1,
        episode: candidate.episode,
        ...(candidate.globalEpisode !== undefined ? { globalEpisode: candidate.globalEpisode } : {}),
      };
    }

    const continuation = samePlayIntent(session.activePlayIntent, session.playIntent);

    const previous = session.current;
    if (previous) {
      ctx.lifecycle?.report(session, 'stopped', previous, true);
      try { await ctx.lifecycle?.saveHistory(session, previous); }
      catch (error) { session.reportError = codeOf(error); }
      if (!ctx.valid(session, generation)) return false;
    }
    const occurrenceId = randomUUID();
    session.current = {
      id: occurrenceId,
      occurrenceId,
      candidate,
      descriptor,
      play,
      generation,
      explicit,
      intent: clone(session.playIntent),
      position: position !== undefined ? position
        : continuation ? session.position
        : (!session.resumeCandidateId || session.resumeCandidateId === candidate.id ? session.resumePosition : 0),
      paused: paused !== undefined ? paused : continuation ? session.paused : false,
    };
    session.lastFailed = null;
    session.activePlayIntent = clone(session.playIntent);
    session.position = session.current.position;
    session.paused = session.current.paused;
    session.duration = 0;
    session.stage = 'playing';
    session.error = null;
    debug?.emit({
      level: 'info', cat: 'film-playback', sub: 'film.playback', event: 'playback.resolved',
      data: {
        sessionId: session.id, occurrenceId, candidateId: candidate.id,
        sourceKey: candidate.source.key, provider: candidate.panProvider ?? candidate.provider ?? null,
        quality: candidate.quality ?? null, explicit, continuation,
      },
    });
    ctx.publish(session);
    return true;
  }

  async function tryCandidate(session, generation, { affinityOnly = false, refresh = false,
    skipCandidateIds = [] } = {}) {
    const attempted = new Set(skipCandidateIds);
    const multiSeason = ctx.browsing.isMultiSeasonSession(session);
    const preferSeason = session.playIntent.season ?? 0;

    while (ctx.valid(session, generation)) {
      let candidate = session.explicitCandidateId ? session.candidates.get(session.explicitCandidateId) : null;
      const explicit = Boolean(candidate);
      if (candidate && !ctx.candidates.candidateAllowed(session, candidate, { explicit, intent: session.playIntent })) {
        candidate = null;
      }
      if (session.explicitCandidateId && !candidate) return false;

      if (!candidate) {
        const available = [...session.candidates.values()].filter(value =>
          !attempted.has(value.id) &&
          !session.excluded.has(value.id) &&
          !(value.fileIdentity && session.excluded.has(value.fileIdentity)) &&
          ctx.candidates.candidateAllowed(session, value));

        const filtered = affinityOnly && session.affinity
          ? available.filter(value =>
            value.source.key === session.affinity.sourceKey &&
            (value.detailId ?? value.source.detailId) === session.affinity.detailId &&
            (session.affinity.lineId === undefined || value.lineId === session.affinity.lineId))
          : available;

        filtered.sort((a, b) => {
          if (session.resumeCandidateId) {
            const rDiff = Number(b.id === session.resumeCandidateId) - Number(a.id === session.resumeCandidateId);
            if (rDiff) return rDiff;
          }
          // Context affinity: keep continuous playback on the same (source, line) when default constraint!
          if (session.affinity && session.constraint.action === 'default') {
            const sameLine = c => c.source.key === session.affinity.sourceKey &&
              (c.detailId ?? c.source.detailId) === session.affinity.detailId &&
              (session.affinity.lineId === undefined || c.lineId === session.affinity.lineId);
            const aAff = Number(sameLine(a)), bAff = Number(sameLine(b));
            if (aAff !== bAff) return bAff - aAff;
          }
          return compareCandidates(a, b, {
            preferences: ctx.preferences(),
            constraint: session.constraint,
            current: session.current?.candidate ?? session.actionCurrent,
            multiSeason,
            preferSeason,
          });
        });
        candidate = filtered[0];
      }

      if (!ctx.valid(session, generation)) return false;
      session.explicitCandidateId = null;
      if (!candidate) return false;
      if (!ctx.currentSource(session, candidate.source)) {
        attempted.add(candidate.id);
        continue;
      }

      session.stage = 'resolving'; session.error = null; ctx.publish(session);
      try {
        const resolved = await ctx.runIO(session, generation, candidate.source, candidate, async () => {
          if (refresh) await data.invalidateResolvedAddress(candidate, { canSchedule: () => ctx.valid(session, generation) });
          const descriptor = await data.resolve(candidate, { canSchedule: () => ctx.valid(session, generation) });
          if (!ctx.candidates.candidateAllowed(session, candidate, { explicit })) {
            return false;
          }
          if (!ctx.valid(session, generation)) return false;
          const play = await streamCleaner.cleanPlayPayload(descriptor, { scope: descriptor.scope });
          if (!ctx.valid(session, generation)) return false;
          return installResolved(session, candidate, descriptor, play, generation, {
            explicit, paused: session.requestedPaused,
          });
        });
        if (resolved) return true;
        attempted.add(candidate.id);
      } catch (error) {
        if (!ctx.valid(session, generation)) return false;
        session.lastFailed = {
          candidate,
          intent: clone(session.playIntent),
          position: session.current?.candidate.id === candidate.id ? session.position : session.resumePosition,
          paused: session.paused,
        };
        ctx.excluded(session, candidate);
        session.selectionError = codeOf(error);
        ctx.publish(session);
      }
    }
    return false;
  }

  async function consumeResult(session, result, generation, preferredLineId = null) {
    if (!ctx.valid(session, generation) || !result || !ctx.currentSource(session, result.source)) return false;
    if (result.source.engine === 'pan') return false;
    const detail = await ctx.candidates.loadDetail(session, result, generation, false, false);
    if (!detail || !ctx.valid(session, generation)) return false;
    const skipCandidateIds = (result.recognitionCache?.candidates ?? [])
      .filter(isUnexpandedHostedShare).map(candidate => candidate.id);
    if (await tryCandidate(session, generation, { refresh: session.refreshResolution, skipCandidateIds })) return true;
    return expandResultLines(session, result, detail, generation, preferredLineId);
  }

  async function manualOutcome(row, error) {
    if (error && cancelled(error)) return;
    await library.update(document => {
      const entry = document.manual.find(item => item?.id === row.id);
      if (!entry || entry.enabled === false || manualIdentity(entry) !== manualIdentity(row)) return;
      entry.failureCount = error ? entry.failureCount + 1 : 0;
      if (entry.autoDisable && entry.failureCount >= 3) entry.enabled = false;
    });
  }

  async function tryHistoryShareBootstrap(session, savedHistory, generation) {
    if (!savedHistory?.share?.provider || !savedHistory.share.url) return false;
    if (ctx.candidates.isLineBlocked(session, savedHistory.sourceKey, savedHistory.detailId, savedHistory.lineId)) {
      return false;
    }
    const source = savedHistory.sourceKey?.startsWith('manual:')
      ? { key: savedHistory.sourceKey, engine: 'pan', name: savedHistory.lineLabel || '历史网盘', detailId: savedHistory.detailId }
      : session.sources.find(s => s.key === savedHistory.sourceKey);
    if (!source || (source.engine !== 'pan' && !ctx.smartSourceAllowed(session, source))) return false;

    try {
      const line = await ctx.runIO(session, generation, source, { provider: savedHistory.share.provider }, () =>
        data.expand({ ...source, detailId: savedHistory.detailId }, {
          id: savedHistory.lineId,
          label: savedHistory.lineLabel || savedHistory.share.provider,
          provider: savedHistory.share.provider,
          episodes: [{
            id: savedHistory.lineId,
            name: savedHistory.title || session.fallbackTitle,
            share: { ...savedHistory.share },
          }],
        }, { canSchedule: () => ctx.valid(session, generation) }));
      if (!ctx.valid(session, generation)) return false;

      await ctx.candidates.addResults(session, source, [{ id: savedHistory.detailId, title: savedHistory.title }], {
        kind: 'linked',
        admitted: () => ctx.valid(session, generation),
      });
      const result = session.results.find(r => r.source.key === source.key && r.source.detailId === savedHistory.detailId);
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
      await ctx.candidates.ensureRecognized(session, result, 'playback');
      if (!ctx.valid(session, generation)) return false;
      return await tryCandidate(session, generation, { refresh: session.refreshResolution });
    } catch {
      return false;
    }
  }

  async function run(session, generation) {
    try {
      await session.initialization;
      if (!ctx.valid(session, generation)) return;
      if (session.noSources) {
        session.stage = 'unavailable'; session.error = 'NO_VIDEO_SOURCES'; ctx.publish(session); return;
      }
      ctx.metadata.requireFreshMetadata(session);

      // Direct file click or single-site Category entry (before user clicks "加载更多"):
      if (session.playIntent.mode === 'direct' || session.playIntent.sourceFilter) {
        if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;
        if (session.playIntent.mode === 'direct' && session.playIntent.candidateId) {
          const candidate = session.candidates.get(session.playIntent.candidateId);
          const result = candidate && session.results.find(value => value.source.key === candidate.source.key &&
            value.source.detailId === candidate.detailId);
          if (candidate && result && ctx.currentSource(session, result.source)) {
            const detail = result.detail ?? await ctx.candidates.loadDetail(session, result, generation, false, false);
            if (!detail || !ctx.valid(session, generation)) return;
            const line = detail.lines.find(value => String(value.id) === String(candidate.lineId));
            requireValue(line, 'NOT_FOUND');
            if (!line.expanded) {
              const panSettings = await data.interceptionSettings();
              const shouldExpand = result.source.engine === 'pan'
                ? line.episodes.some(item => item.share)
                : line.episodes.some(item => item.share && parseShare(item.playId) !== null &&
                  panSettings.providers?.[item.share.provider] === true);
              if (shouldExpand) {
                const expanded = await data.expand(result.source, line, { canSchedule: () => ctx.valid(session, generation), panSettings });
                replaceLine(result, detail, detail.lines.findIndex(value => value.id === line.id), expanded);
                await ctx.candidates.ensureRecognized(session, result, 'playback');
              }
            }
            const refreshed = [...session.candidates.values()].find(value => value.source.key === result.source.key &&
              value.detailId === result.source.detailId && String(value.lineId) === String(candidate.lineId) &&
              String(value.playId) === String(candidate.playId));
            if (refreshed) {
              session.explicitCandidateId = refreshed.id;
              if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;
            }
          }
          if (!ctx.valid(session, generation)) return;
          session.stage = 'unavailable';
          session.error = ctx.selectionError(session, 'MEDIA_UNAVAILABLE');
          ctx.publish(session);
          return;
        }
        const filter = session.playIntent.sourceFilter;
        if (filter) {
          const result = session.results.find(r => r.source.key === filter.sourceKey && r.source.detailId === filter.detailId);
          if (result) {
            const detail = await ctx.candidates.loadDetail(session, result, generation, false, false);
            if (detail && ctx.valid(session, generation)) {
              // If episode wasn't chosen yet on a single-site category card, pick first episode/file now!
              if (session.kind === 'tv' && session.playIntent.episode === undefined && !session.explicitCandidateId) {
                const cands = result.recognitionCache?.candidates ?? [];
                const firstPlayable = cands[0];
                if (firstPlayable) {
                  if (firstPlayable.episode > 0) {
                    session.playIntent = { ...session.playIntent, season: firstPlayable.season ?? 1, episode: firstPlayable.episode };
                  } else {
                    session.explicitCandidateId = firstPlayable.id;
                  }
                }
              }
              if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;
              if (await expandResultLines(session, result, detail, generation, filter.lineId)) {
                return;
              }
              // After expanding share line on single-site card, pick first playable candidate if needed:
              if (session.kind === 'tv' && session.playIntent.episode === undefined && !session.explicitCandidateId) {
                const cands = result.recognitionCache?.candidates ?? [];
                const firstPlayable = cands[0];
                if (firstPlayable) {
                  session.explicitCandidateId = firstPlayable.id;
                  if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;
                }
              }
            }
          }
        }
        if (!ctx.valid(session, generation)) return;
        session.stage = 'unavailable';
        session.error = ctx.selectionError(session, 'MEDIA_UNAVAILABLE');
        ctx.publish(session);
        return;
      }

      // Ensure TMDB season metadata is fresh when playing a TV episode with TMDB mounted
      const primaryMeta = ctx.metadata.playbackMetadataSource(session);
      if (session.kind === 'tv' && primaryMeta?.provider === 'tmdb' && session.playIntent.season !== undefined) {
        await ctx.metadata.ensureSeasonLoaded(session, primaryMeta, session.playIntent.season, {
          canSchedule: () => ctx.valid(session, generation),
        });
        if (!ctx.valid(session, generation)) return;
      }

      // Stage 0: Context affinity and session candidates.
      session.stage = 'cached'; ctx.publish(session);
      if (!ctx.valid(session, generation)) return;
      if (session.affinity && session.constraint.action === 'default' &&
          await tryCandidate(session, generation, { affinityOnly: true, refresh: session.refreshResolution })) {
        return;
      }
      if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;

      // If an affine source (e.g. raw split card's Site 2) hasn't loaded its detail yet, consume ONLY it first!
      const visited = new Set();
      if (session.affinity && session.constraint.action === 'default') {
        const affineResult = session.results.find(r =>
          r.source.key === session.affinity.sourceKey && r.source.detailId === session.affinity.detailId);
        if (affineResult && !affineResult.attachedDisplayOnly) {
          visited.add(affineResult.id);
          if (await consumeResult(session, affineResult, generation, session.affinity.lineId)) return;
        }
      }

      // =========================================================================
      // Stage 1: Playback History (`history_list` direct pan share -> `history_detail`)
      // =========================================================================
      const savedHistory = await library.history(session.targetId);
      if (!ctx.valid(session, generation)) return;
      if (savedHistory) {
        session.stage = 'history'; ctx.publish(session);
        // 1a. history_list: direct pan share expansion without spider detail!
        if (await tryHistoryShareBootstrap(session, savedHistory, generation)) return;
        if (!ctx.valid(session, generation)) return;
        // 1b. history_detail: load historical site detail prioritizing historical lineId!
        const histSource = session.sources.find(s => s.key === savedHistory.sourceKey);
        if (histSource && isIdentifier(savedHistory.detailId) && ctx.smartSourceAllowed(session, histSource)) {
          await ctx.candidates.addResults(session, histSource, [{ id: savedHistory.detailId, title: savedHistory.title }], {
            kind: 'linked',
            admitted: () => ctx.valid(session, generation),
          });
          const histResult = session.results.find(r => r.source.key === histSource.key && r.source.detailId === savedHistory.detailId);
          if (histResult && !visited.has(histResult.id)) {
            histResult.linkedHistory = true;
            visited.add(histResult.id);
            if (await consumeResult(session, histResult, generation, savedHistory.lineId)) return;
          }
        }
      }

      // =========================================================================
      // Stage 2: Manual Matches (`manual_list` pan share & `manual_detail` site)
      // =========================================================================
      const manualRows = library.read().manual.filter(row => row?.targetId === session.targetId && row.enabled !== false);
      if (manualRows.length) {
        session.stage = 'manual'; ctx.publish(session);
        for (const row of manualRows) {
          if (!ctx.valid(session, generation)) return;
          if (row.errorCode) {
            session.selectionError = row.errorCode;
            continue;
          }
          if (row.share) {
            const source = {
              key: `manual:${row.id}`,
              engine: 'pan',
              name: row.name || '人工匹配',
              detailId: row.id,
              ...(row.seasonHint !== undefined ? { manualSeasonHint: row.seasonHint } : {}),
            };
            try {
              const line = await ctx.runIO(session, generation, source, { provider: row.provider }, () =>
                data.expand(source, {
                  id: row.id,
                  label: row.name || row.provider,
                  provider: row.provider,
                  episodes: [{ id: row.id, name: row.name || session.fallbackTitle, share: { ...row.share, provider: row.provider } }],
                }, { canSchedule: () => ctx.valid(session, generation) }));
              if (!ctx.valid(session, generation)) return;
              await ctx.candidates.addResults(session, source, [{ id: row.id, title: row.title || session.fallbackTitle }], {
                kind: 'linked',
                admitted: () => ctx.valid(session, generation),
              });
              const result = session.results.find(v => v.id === identity(source.key, row.id));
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
              await ctx.candidates.ensureRecognized(session, result, 'playback');
              await ctx.tracked(manualOutcome(row, null));
              if (!ctx.valid(session, generation)) return;
              if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;
            } catch (error) {
              if (!ctx.valid(session, generation)) return;
              await ctx.tracked(manualOutcome(row, error));
              session.selectionError = codeOf(error);
              ctx.publish(session);
            }
            continue;
          }

          const source = session.sources.find(s => s.key === row.sourceKey);
          if (!source || !isIdentifier(row.detailId) || source.enabled === false) continue;
          await ctx.candidates.addResults(session, source, [{ id: row.detailId, title: row.title || session.fallbackTitle }], {
            kind: 'linked',
            admitted: () => ctx.valid(session, generation),
          });
          const result = session.results.find(r => r.source.key === source.key && r.source.detailId === row.detailId);
          if (!result || visited.has(result.id)) continue;
          result.manualId = row.id;
          result.manualIdentity = manualIdentity(row);
          if (row.seasonHint !== undefined) result.source.manualSeasonHint = row.seasonHint;
          visited.add(result.id);
          const found = await consumeResult(session, result, generation);
          if (ctx.valid(session, generation)) {
            await ctx.tracked(manualOutcome(row, result.error ? fail(result.error) : null));
          }
          if (found) return;
        }
      }

      // =========================================================================
      // Stage 3: Smart Search (Lightweight Pre-Sorted Results -> Progressive Site Search)
      // =========================================================================
      session.stage = 'searching'; ctx.publish(session);
      let targetSeason = session.playIntent.season ?? 0;
      let targetEpisode = session.playIntent.episode ?? 0;

      const trySortedResults = async candidatesList => {
        const sorted = ctx.candidates.sortResultsForSmartSearch(session, candidatesList, targetSeason, targetEpisode);
        for (const result of sorted) {
          if (!ctx.valid(session, generation)) return false;
          if (visited.has(result.id)) continue;
          if (!ctx.smartSourceAllowed(session, result.source)) continue;
          if (!await ctx.candidates.smartResultEligible(session, result, targetSeason)) continue;
          visited.add(result.id);
          if (await consumeResult(session, result, generation)) return true;
        }
        return false;
      };

      if (await trySortedResults(session.results)) return;

      if (session.kind === 'tv' && !ctx.metadata.playbackMetadata(session) && ctx.browsing.hasSmartList(session)) {
        const { orderedSeasons, seasonEpisodes } = ctx.browsing.smartListSeasons(session);
        if (orderedSeasons.length > 0 && !orderedSeasons.includes(targetSeason)) {
          const nextSeason = orderedSeasons[0];
          const eps = [...(seasonEpisodes.get(nextSeason)?.keys() ?? [])].sort((a, b) => a - b);
          const nextEpisode = eps.length && !eps.includes(targetEpisode) ? eps[0] : (targetEpisode || 1);
          session.browsing.season = nextSeason;
          session.playIntent = { ...session.playIntent, season: nextSeason, episode: nextEpisode };
          targetSeason = nextSeason;
          targetEpisode = nextEpisode;
          ctx.publish(session);
          if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;
          if (await trySortedResults(session.results)) return;
        }
      }

      for (const source of session.sources) {
        if (!ctx.valid(session, generation)) return;
        if (session.playIntent.sourceFilter && source.key !== session.playIntent.sourceFilter.sourceKey) continue;
        if (!ctx.smartSourceAllowed(session, source)) continue;
        const state = session.search.get(source.key);
        while (ctx.valid(session, generation) && state && !state.completed && !state.error) {
          const ok = await ctx.runIO(session, generation, source, null, () => ctx.candidates.searchPage(session, source));
          if (!ok || !ctx.valid(session, generation)) break;
          // Refresh Smart List / source menu if no metadata was mounted and >=2 results arrived!
          if (session.metadataSources.length === 0 && session.browsing.sourceId === null && ctx.browsing.hasSmartList(session)) {
            session.browsing.sourceId = 'smart';
            ctx.publish(session);
          } else if (session.metadataSources.length === 0 && session.browsing.sourceId === null && session.results.length > 0) {
            session.browsing.sourceId = session.results[0].id;
            ctx.publish(session);
          }
          const siteResults = session.results.filter(r => r.source.key === source.key);
          if (await trySortedResults(siteResults)) return;
        }
      }

      if (!ctx.valid(session, generation)) return;
      session.discoveryComplete = true;
      // Relax early-stop quality/pan gate once all sources have been searched & inspected.
      if (await tryCandidate(session, generation, { refresh: session.refreshResolution })) return;

      session.stage = 'unavailable';
      session.error = ctx.selectionError(session,
        [...session.search.values()].find(v => v.error)?.error ?? 'NO_MATCH');
      ctx.publish(session);
    } catch (error) {
      if (ctx.valid(session, generation)) {
        session.stage = 'error';
        session.error = ctx.selectionError(session, codeOf(error));
        ctx.publish(session);
      }
    }
  }

  function start(session, {
    constraint = { action: 'default' },
    explicitCandidateId = null,
    feedbackFailure = null,
    paused,
    refresh = false,
  } = {}) {
    const requestKey = identity(session.playIntent, constraint, explicitCandidateId, paused, refresh);
    if (session.runKey === requestKey && session.runWork && !session.stopped) return session.runWork;
    void ctx.cancelCalculations(session, 'playback');
    session.generation++;
    session.stopped = false;
    session.explicitCandidateId = explicitCandidateId;
    session.requestedPaused = paused;
    session.refreshResolution = refresh;
    session.feedbackFailure = feedbackFailure;
    session.selectionError = null;
    session.constraint = clone(constraint);
    if (session.current) session.actionCurrent = session.current.candidate;
    session.error = null;
    session.stage = session.noSources ? 'unavailable' : 'cached';
    if (session.noSources) session.error = 'NO_VIDEO_SOURCES';
    ctx.publish(session);
    if (session.noSources) return Promise.resolve();

    const work = ctx.tracked(run(session, session.generation));
    session.runKey = requestKey;
    session.runWork = work;
    session.runGeneration = session.generation;
    void work.finally(() => { if (session.runWork === work) session.runWork = null; }).catch(() => {});
    return work;
  }

  function adjacent(session, direction) {
    if (session.kind === 'movie') return null;
    const primaryMeta = ctx.metadata.playbackMetadata(session);
    if (primaryMeta) {
      const visible = ctx.metadata.episodeProjection(session, primaryMeta).visible;
      const idx = visible.findIndex(v =>
        (v.globalEpisode !== undefined && v.globalEpisode === session.playIntent.globalEpisode) ||
        (v.season === session.playIntent.season && v.episode === session.playIntent.episode));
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

    if (ctx.browsing.hasSmartList(session)) {
      const { orderedSeasons, seasonEpisodes } = ctx.browsing.smartListSeasons(session);
      const flat = [];
      for (const s of orderedSeasons) {
        const eps = [...(seasonEpisodes.get(s)?.keys() ?? [])].sort((a, b) => a - b);
        for (const ep of eps) flat.push({ season: s, episode: ep });
      }
      const idx = flat.findIndex(v => v.season === session.playIntent.season && v.episode === session.playIntent.episode);
      const next = idx >= 0 ? flat[idx + direction] : null;
      if (!next) return null;
      return { intent: { mode: 'smart', kind: 'tv', season: next.season, episode: next.episode } };
    }

    const activeCand = session.current?.candidate ?? session.lastFailed?.candidate ?? session.actionCurrent;
    if (!activeCand) return null;
    const result = session.results.find(r => r.source.key === activeCand.source.key && r.source.detailId === activeCand.detailId);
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
        kind: session.kind,
        candidateId: nextCand.id,
        ...(nextCand.season ? { season: nextCand.season } : {}),
        ...(nextCand.episode ? { episode: nextCand.episode } : {}),
      },
      candidateId: nextCand.id,
    };
  }

  async function selectItem(session, itemId) {
    requireValue(typeof itemId === 'string' && itemId.length > 0);
    session.userSelected = true;

    if (itemId.startsWith('ep:')) {
      const parts = itemId.slice(3).split(':').map(Number);
      const [season, episode, globalEpisode] = parts;
      requireValue(Number.isSafeInteger(season) && Number.isSafeInteger(episode) && episode > 0);
      const nextIntent = {
        mode: 'smart',
        kind: 'tv',
        season,
        episode,
        ...(Number.isSafeInteger(globalEpisode) && globalEpisode > 0 ? { globalEpisode } : {}),
      };
      if (!samePlayIntent(session.playIntent, nextIntent)) {
        session.excluded.clear();
        session.resumePosition = 0;
        session.resumeCandidateId = null;
      }
      session.playIntent = nextIntent;
      session.browsing.season = season;
      await start(session);
      return;
    }

    if (itemId.startsWith('smart:')) {
      const parts = itemId.slice(6).split(':').map(Number);
      const [season, episode] = parts;
      requireValue(Number.isSafeInteger(season) && season > 0 && Number.isSafeInteger(episode) && episode > 0);
      const nextIntent = { mode: 'smart', kind: 'tv', season, episode };
      if (!samePlayIntent(session.playIntent, nextIntent)) {
        session.excluded.clear();
        session.resumePosition = 0;
        session.resumeCandidateId = null;
      }
      session.playIntent = nextIntent;
      session.browsing.season = season;
      await start(session);
      return;
    }

    if (itemId.startsWith('cand:')) {
      const candidateId = itemId.slice(5);
      const candidate = session.candidates.get(candidateId);
      requireValue(candidate, 'NOT_FOUND');
      session.excluded.clear();
      session.resumePosition = 0;
      session.resumeCandidateId = null;
      session.playIntent = {
        mode: 'direct',
        kind: session.kind,
        candidateId: candidate.id,
        ...(candidate.season ? { season: candidate.season } : {}),
        ...(candidate.episode ? { episode: candidate.episode } : {}),
        ...(candidate.globalEpisode ? { globalEpisode: candidate.globalEpisode } : {}),
      };
      await start(session, { explicitCandidateId: candidate.id });
      return;
    }

    throw fail('INVALID_REQUEST');
  }

  async function moveEpisode(session, direction) {
    const next = adjacent(session, direction);
    requireValue(next, 'NO_MATCH');
    session.userSelected = true;
    session.excluded.clear();
    session.resumePosition = 0;
    session.resumeCandidateId = null;
    session.playIntent = next.intent;
    if (next.intent.season) session.browsing.season = next.intent.season;
    await start(session, { explicitCandidateId: next.candidateId ?? null });
  }

  async function waitForRun(session, signal) {
    while (session.runWork) {
      const work = session.runWork;
      if (!signal) await work;
      else await new Promise((resolve, reject) => {
        const cancel = () => reject(fail('CANCELLED'));
        signal.addEventListener('abort', cancel, { once: true });
        if (signal.aborted) cancel();
        work.then(resolve, reject).finally(() => signal.removeEventListener('abort', cancel));
      });
      if (session.runWork === work) return;
    }
  }

  return {
    start,
    adjacent,
    selectItem,
    moveEpisode,
    async resolvePlay(input, { signal } = {}) {
      requireValue(object(input) && text(input.sessionId), 'INVALID_REQUEST');
      const session = ctx.get(input.sessionId);
      await session.initialization;
      requireValue(!signal?.aborted && ctx.valid(session, session.generation), 'CANCELLED');
      const action = input.action ?? (input.mode === 'direct' || input.direct || input.itemId ? 'direct' : 'play');
      requireValue(input.mode === undefined || ['direct', 'smart'].includes(input.mode), 'INVALID_REQUEST');
      requireValue(input.action === undefined || ['play', 'switch', 'retry', 'pan', 'quality', 'next', 'previous',
        'reset_skip', 'direct'].includes(input.action), 'INVALID_REQUEST');
      let resultMode = action === 'direct' ? 'direct' : 'smart';
      if (action === 'direct') {
        const direct = input.direct;
        const itemId = input.itemId;
        requireValue(input.paused === undefined || typeof input.paused === 'boolean', 'INVALID_REQUEST');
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
        let candidate = itemId && (itemId.startsWith('cand:') || session.candidates.has(itemId))
          ? session.candidates.get(itemId.startsWith('cand:') ? itemId.slice(5) : itemId)
          : undefined;
        if (!candidate) {
          const sourceKey = direct?.sourceKey ?? input.sourceKey;
          const detailId = direct?.detailId ?? input.detailId;
          const result = sourceKey !== undefined && detailId !== undefined
            ? session.results.find(value => value.source.key === sourceKey && value.source.detailId === detailId)
            : session.results.find(value => value.id === session.browsing.sourceId);
          requireValue(result, 'NOT_FOUND');
          requireValue(!direct?.sourceKey || direct.sourceKey === result.source.key, 'NOT_FOUND');
          requireValue(direct?.detailId === undefined || direct.detailId === result.source.detailId, 'NOT_FOUND');
          const generation = session.generation;
          const detail = result.detail ?? await ctx.candidates.loadDetail(session, result, generation, false, false);
          requireValue(detail, ctx.selectionError(session, 'NOT_FOUND'));
          const panSettings = await data.interceptionSettings({ signal });
          for (let index = 0; index < detail.lines.length; index++) {
            const currentLine = detail.lines[index];
            const expectedLineId = direct?.lineId ?? input.lineId ?? session.browsing.lineId;
            if (expectedLineId !== undefined && String(currentLine.id) !== String(expectedLineId)) continue;
            const line = result.baseDetail?.lines.find(value => String(value.id) === String(currentLine.id)) ?? currentLine;
            if (line.expanded) continue;
            const expand = result.source.engine === 'pan'
              ? line.episodes.some(episode => episode.share)
              : line.episodes.some(episode => episode.share && parseShare(episode.playId) !== null &&
                panSettings.providers?.[episode.share.provider] === true);
            if (expand) {
              const expanded = await data.expand(result.source, line, {
                canSchedule: () => ctx.valid(session, generation), panSettings,
              });
              replaceLine(result, detail, index, expanded);
            }
          }
          await ctx.candidates.ensureRecognized(session, result, 'playback');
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
          candidate = [...session.candidates.values()].find(value => value.source.key === result.source.key &&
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
              kind: session.kind,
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
        session.candidates.set(candidate.id, candidate);
        session.excluded.clear();
        resultMode = 'direct';
        const previousIntent = session.playIntent;
        session.playIntent = { mode: 'direct', kind: session.kind, candidateId: candidate.id,
          ...(candidate.season ?? previousIntent.season ? { season: candidate.season ?? previousIntent.season } : {}),
          ...(candidate.episode ?? previousIntent.episode ? { episode: candidate.episode ?? previousIntent.episode } : {}),
          ...(candidate.globalEpisode ?? previousIntent.globalEpisode
            ? { globalEpisode: candidate.globalEpisode ?? previousIntent.globalEpisode } : {}) };
        await start(session, { explicitCandidateId: candidate.id, paused: input.paused });
      } else if (action === 'retry' && session.playIntent.mode === 'direct' && session.current?.candidate) {
        const candidate = session.current.candidate;
        session.lastFailed = { ...session.current, position: session.position, paused: session.paused };
        session.candidates.set(candidate.id, candidate);
        resultMode = 'direct';
        await start(session, {
          explicitCandidateId: candidate.id,
          paused: input.paused ?? session.paused,
          refresh: true,
        });
      } else if (action === 'play' && session.playIntent.mode === 'direct') {
        const candidate = session.candidates.get(session.playIntent.candidateId);
        requireValue(candidate, 'NOT_FOUND');
        resultMode = 'direct';
        await start(session, { explicitCandidateId: candidate.id, paused: input.paused, refresh: true });
      } else {
        requireValue(input.mode !== 'direct' && ['smart', 'play'].includes(input.mode ?? 'smart') &&
          ['play', 'switch', 'retry', 'pan', 'quality', 'next', 'previous', 'reset_skip'].includes(action),
        'INVALID_REQUEST');
        requireValue(input.paused === undefined || typeof input.paused === 'boolean', 'INVALID_REQUEST');
        requireValue((input.season === undefined && input.episode === undefined) ||
          session.kind === 'tv' && Number.isSafeInteger(input.season) && input.season > 0 &&
          Number.isSafeInteger(input.episode) && input.episode > 0, 'INVALID_REQUEST');
        requireValue(input.failedCandidateId === undefined || action === 'switch', 'INVALID_REQUEST');
        if (Number.isSafeInteger(input.season) && input.season > 0 ||
            Number.isSafeInteger(input.episode) && input.episode > 0) {
          requireValue(session.kind === 'tv' && Number.isSafeInteger(input.season) && input.season > 0 &&
            Number.isSafeInteger(input.episode) && input.episode > 0, 'INVALID_REQUEST');
          session.playIntent = { mode: 'smart', kind: 'tv', season: input.season, episode: input.episode };
        }
        if (action === 'reset_skip') session.excluded.clear();
        if ((action === 'switch' || action === 'pan' || action === 'quality') && input.failedCandidateId === undefined) {
          if (session.current?.candidate) ctx.excluded(session, session.current.candidate);
          session.affinity = null;
          session.currentSource = null;
        }
        if ((action === 'retry' || action === 'switch' || action === 'play') &&
            !session.lastFailed?.candidate && session.current?.candidate) {
          session.lastFailed = { ...session.current, position: session.position, paused: session.paused };
        }
        if ((action === 'switch' || action === 'pan' || action === 'quality') && session.playIntent.mode === 'direct') {
          const active = session.current?.candidate ?? session.actionCurrent ?? session.lastFailed?.candidate;
          session.playIntent = active?.episode > 0
            ? { mode: 'smart', kind: 'tv', season: active.season ?? session.playIntent.season ?? 1,
              episode: active.episode,
              ...(active.globalEpisode ?? session.playIntent.globalEpisode
                ? { globalEpisode: active.globalEpisode ?? session.playIntent.globalEpisode } : {}) }
            : { mode: 'smart', kind: session.kind };
        }
        if (input.failedCandidateId !== undefined) {
          requireValue(text(input.failedCandidateId), 'INVALID_REQUEST');
          const selectedFailed = session.current?.candidate.id === input.failedCandidateId
            ? session.current.candidate
            : session.lastFailed?.candidate.id === input.failedCandidateId ? session.lastFailed.candidate : null;
          requireValue(selectedFailed, 'NOT_FOUND');
          ctx.excluded(session, selectedFailed);
          if (session.current?.candidate.id === input.failedCandidateId) {
            session.lastFailed = { ...session.current, position: session.position, paused: session.paused };
          }
          if (action === 'switch') {
            if (!session.lastFailed?.candidate || session.lastFailed.candidate.id !== selectedFailed.id) {
              session.lastFailed = {
                candidate: selectedFailed,
                intent: clone(session.playIntent),
                position: session.resumePosition,
                paused: session.paused,
              };
            }
            session.refreshResolution = true;
            session.resumePosition = 0;
            session.resumeCandidateId = null;
          }
        }
        if (action === 'retry') {
          session.lastFailed ??= session.current ? {
            ...session.current, position: session.position, paused: session.paused,
          } : null;
          const candidate = session.lastFailed?.candidate;
          if (candidate) {
            const candidateIntent = session.lastFailed.intent ?? session.playIntent;
            session.excluded.delete(candidate.id);
            if (candidate.fileIdentity) {
              const sharedCandidateRemains = [...session.candidates.values()].some(value =>
                value.fileIdentity === candidate.fileIdentity && value.id !== candidate.id && !session.excluded.has(value.id));
              if (!sharedCandidateRemains) session.excluded.delete(candidate.fileIdentity);
            }
            session.playIntent = candidateIntent.mode === 'direct' && candidate.episode > 0
              ? { ...candidateIntent, mode: 'smart' }
              : candidateIntent.mode === 'direct' ? { mode: 'smart', kind: session.kind } : clone(candidateIntent);
            session.resumePosition = session.lastFailed.position ?? session.resumePosition;
            session.resumeCandidateId = candidate.id;
            session.activePlayIntent = clone(session.playIntent);
            session.position = session.resumePosition;
          }
        }
        if (action === 'play' && session.lastFailed?.candidate) {
          const candidate = session.lastFailed.candidate;
          session.excluded.delete(candidate.id);
          if (candidate.fileIdentity) {
            const sharedCandidateRemains = [...session.candidates.values()].some(value =>
              value.fileIdentity === candidate.fileIdentity && value.id !== candidate.id && !session.excluded.has(value.id));
            if (!sharedCandidateRemains) session.excluded.delete(candidate.fileIdentity);
          }
          session.playIntent = clone(session.lastFailed.intent ?? session.playIntent);
          session.resumePosition = session.lastFailed.position ?? session.resumePosition;
          session.resumeCandidateId = candidate.id;
          session.activePlayIntent = clone(session.playIntent);
          session.position = session.resumePosition;
        }
        if (action === 'next' || action === 'previous') {
          const next = adjacent(session, action === 'next' ? 1 : -1);
          requireValue(next, 'NO_MATCH');
          session.excluded.clear();
          session.resumePosition = 0;
          session.resumeCandidateId = null;
          session.playIntent = next.intent;
          if (next.intent.season) session.browsing.season = next.intent.season;
        }
        const constraint = action === 'pan' ? { action: 'pan', provider: input.pan }
          : action === 'quality' ? { action: 'quality', quality: input.quality }
            : action === 'switch' ? { action: 'default' } : { action: 'default' };
        requireValue(action !== 'pan' || providerFamily(input.pan), 'INVALID_REQUEST');
        requireValue(action !== 'quality' || qualityKey(input.quality) || String(input.quality).toLowerCase() === '8k', 'INVALID_REQUEST');
        const restorePaused = input.paused ?? (action === 'retry' || action === 'play' || action === 'switch'
          ? session.lastFailed?.paused : undefined);
        await start(session, { constraint, paused: restorePaused, refresh: action === 'retry' || action === 'switch' });
      }
      requireValue(!signal?.aborted, 'CANCELLED');
      await waitForRun(session, signal);
      requireValue(!signal?.aborted, 'CANCELLED');
      const selected = session.current;
      requireValue(selected?.play && selected.candidate && selected.generation === session.generation,
        ctx.selectionError(session, 'MEDIA_UNAVAILABLE'));
      const play = fields(selected.play, ['parse', 'url', 'header', 'headers', 'format', 'drm', 'watchReport']);
      const snapshot = ctx.snapshot.build(session);
      return {
        sessionId: session.id,
        occurrenceId: selected.occurrenceId,
        candidateId: selected.candidate.id,
        mode: resultMode,
        play: clone(play),
        sourceInfo: {
          sourceKey: selected.candidate.source.key,
          detailId: selected.candidate.detailId ?? selected.candidate.source.detailId,
          lineId: selected.candidate.lineId,
          sourceLabel: sourceLabel(selected.candidate),
          episodeLabel: episodeLabel(selected.intent, selected.candidate),
          title: ctx.metadata.buildWorkInfo(session).title,
          ...(selected.candidate.quality ? { quality: selected.candidate.quality } : {}),
          ...(selected.candidate.panProvider ?? selected.candidate.provider
            ? { pan: selected.candidate.panProvider ?? selected.candidate.provider } : {}),
        },
        resumePosition: selected.position,
        snapshot,
      };
    },
  };
}
