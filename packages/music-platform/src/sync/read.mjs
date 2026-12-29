// SPDX-License-Identifier: GPL-3.0-only
// Fixed iWebPlus / api-enhanced / QQMusicApi / KuGouMusicApi library recipes.
import { number, required, scalar, song as minimalSong } from '../model.mjs';
import { fail } from '../errors.mjs';
import { wyProvider } from '../providers/wy/index.mjs';
import { txProvider } from '../providers/tx.mjs';
import { kgProvider } from '../providers/kg.mjs';

const providers = { wy: wyProvider, tx: txProvider, kg: kgProvider };
async function allSettledOrThrow(promises) { const settled = await Promise.allSettled(promises); const failed = settled.find(item => item.status === 'rejected'); if (failed) throw failed.reason; return settled.map(item => item.value); }
/** The callback marks the actual send, not an optimistic owner admission. */
export async function settleWrite(c, action) {
  let status = 'notSent';
  const callbacks = {
    dispatched() { c.dispatched(); status = 'unknown'; },
    rejected() { status = 'rejected'; },
  };
  try { return { status: 'confirmed', ...await action(callbacks), errorCode: null }; }
  catch (error) { return { status: error.beforeSend ? 'notSent' : status, errorCode: c.errorCode(error) }; }
}
async function directory(c) {
  c.accountRequired();
  const provider = providers[c.platform];
  if (!provider) fail('UNSUPPORTED');
  const items = [];
  let continuation = null, page = 1;
  do {
    const result = await provider.personalPlaylists(c, { kind: 'all', page, limit: c.platform === 'kg' ? 30 : 100, continuation });
    for (const row of result.items) required(row.id);
    items.push(...result.items);
    if (result.truncated || result.more && !result.continuation) fail('INCOMPLETE_PAGE');
    continuation = result.continuation;
    if (continuation) {
      const next = continuation.page ?? page + 1;
      if (next <= page) fail('INVALID_RESPONSE');
      page = next;
    }
  } while (continuation);
  return items;
}
function subscription(row) {
  return { id: row.action?.id ?? row.id, remoteId: row.action?.id ?? row.id, relationId: row.id,
    name: row.name, cover: row.cover, count: number(row.count), locator: row.locator ?? {} };
}
async function readEntry(c, row) {
  const result = await providers[c.platform]['playlist.complete'](c, { id: row.id, personal: row.locator, refresh: true });
  if (!result.complete || result.more || result.continuation) fail('INCOMPLETE_PAGE');
  const info = song => song?.sources.find(source => source.source === c.platform)?.musicInfo;
  const known = new Map();
  for (const song of result.items) {
    const songId = scalar(info(song)?.songmid);
    if (songId) known.set(songId, song);
  }
  const ids = result.memberIds ?? result.items.map(song => scalar(info(song)?.songmid));
  const occurrences = new Map();
  const members = ids.map((rawId, at) => {
    const memberId = required(rawId);
    const candidate = c.platform === 'kg' ? result.items[at] : known.get(memberId);
    const candidateId = scalar(info(candidate)?.songmid);
    const song = candidateId ? candidate : null;
    const recordingId = c.platform === 'kg' ? (candidateId || memberId) : memberId;
    const occurrence = occurrences.get(memberId) ?? 0;
    occurrences.set(memberId, occurrence + 1);
    return { id: recordingId,
      key: c.platform === 'kg' ? memberId : JSON.stringify([memberId, occurrence]),
      // Membership is a real locator even when optional matching metadata is absent.
      // Empty metadata is not an invented title, artist, or duration.
      song: song ?? minimalSong(c.platform, recordingId, '', '', '', null, ''),
      sort: result.memberSorts?.[at] ?? null, hasMetadata: song != null };
  });
  return { id: row.id, name: row.locator?.systemDefault ? row.name : (result.name || row.name), kind: row.kind ?? 'playlist', writable: row.writable || row.kind === 'favorites',
    systemDefault: Boolean(row.locator?.systemDefault),
    owner: row.ownerId ?? c.account.userId, members,
    locator: { ...row.locator, ...(result.version ? { version: result.version } : {}) } };
}
async function mapBounded(items, limit, action) {
  const results = new Array(items.length);
  for (let offset = 0; offset < items.length; offset += limit) {
    const chunk = items.slice(offset, offset + limit);
    results.splice(offset, chunk.length, ...await allSettledOrThrow(chunk.map((item, index) => action(item, offset + index))));
  }
  return results;
}
export function createSyncReadOperations() { return {  async 'sync.read'(c, { kinds = ['favorites', 'playlist'], collectionId, subscriptionsOnly = false }) {
    let includePlaylists;
    if (!subscriptionsOnly) {
      try { includePlaylists = kinds.includes('playlist'); }
      catch { fail('INVALID_REQUEST'); }
    }
    const items = await directory(c);
    const directoryFacts = items.map(row => ({ id: row.id, name: row.name, kind: row.kind ?? 'playlist',
      owned: Boolean(row.owned), writable: Boolean(row.writable), ownerId: row.ownerId ?? '',
      count: row.count == null ? null : number(row.count), systemDefault: Boolean(row.locator?.systemDefault), locator: row.locator ?? {} }));
    const subscriptions = items.filter(row => !row.owned).map(subscription);
    if (subscriptionsOnly) return { accountId: c.account.userId, directory: directoryFacts, collections: [], subscriptions };
    const collections = [];
    const selected = items.filter(row => row.owned && (row.writable || row.kind === 'favorites') &&
      (collectionId ? row.id === collectionId : kinds.includes(row.kind ?? 'playlist')));
    collections.push(...await mapBounded(selected, 4, row => readEntry(c, row)));
    return { accountId: c.account.userId, directory: directoryFacts, collections, subscriptions: includePlaylists ? subscriptions : [] };
  },
}; }
