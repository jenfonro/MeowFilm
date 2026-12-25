// SPDX-License-Identifier: GPL-3.0-only
// Fixed NetEase song detail batch recipe; see LICENSES/NOTICE.md.
import { array, encodeProtocolJSON, protocolInteger, wySong } from '../../model.mjs';

const idOf = song => song.sources[0]?.musicInfo.songmid ?? '';

export async function wyDetails(c, ids) {
  const result = [];
  const chunks = Array.from({ length: Math.ceil(ids.length / 100) }, (_, index) => ids.slice(index * 100, (index + 1) * 100));
  for (let at = 0; at < chunks.length; at += 4) {
    const values = await Promise.all(chunks.slice(at, at + 4).map(async requested => {
    const data = await c.wy('/api/v3/song/detail', { c: encodeProtocolJSON(requested.map(id => ({ id: protocolInteger(id) }))) }, true);
    const values = array(data?.songs).map(wySong), known = new Map(values.map(song => [idOf(song), song]));
    return [...requested.flatMap(id => known.has(id) ? [known.get(id)] : []),
      ...values.filter(song => !requested.includes(idOf(song)))];
    }));
    result.push(...values.flat());
  }
  return result;
}
