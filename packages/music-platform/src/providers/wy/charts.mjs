// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 jenfonro and iWebPlus contributors; derived from iWebPlayer.
import { array, first, image, input, number, optionalNumber, record, scalar, text, wySong } from "../../model.mjs";
import { browseCard, browsePage, browseSection, songCard } from "../../content.mjs";
import { fail } from "../../errors.mjs";
import { wyDetails } from "./details.mjs";
import { title, cover } from "./dsl.mjs";

export function wyCharts(c, { kind, period = 'daily', year }) {
  const chartKind = input(kind);
  return c.cached(['charts', chartKind, text(period), year ?? null],
    fc => readCharts(fc, { kind: chartKind, period, year }));
}

async function readCharts(c, { kind, period = 'daily', year }) {
  const chartId = 'chart:' + input(kind);
  let items, name, layout = 'song-list';
  if (kind === 'albums' || kind === 'singles') {
    const route = { daily: 'daily', weekly: 'week', yearly: 'year', overall: 'total' }[period];
    if (!route) fail('UNSUPPORTED');
    let resolvedYear;
    if (period === 'yearly') {
      resolvedYear = year == null ? new Date(Date.now()).getUTCFullYear() : number(year, undefined, 'INVALID_REQUEST');
      if (!Number.isInteger(resolvedYear) || resolvedYear < 1900 || resolvedYear > 2200) fail('INVALID_REQUEST');
    }
    const raw = await c.wy('/api/feealbum/songsaleboard/' + route + '/type' + (period === 'yearly' ? '/' : ''),
      { albumType: kind === 'albums' ? 0 : 1, limit: 50, ...(period === 'yearly' ? { year: resolvedYear } : {}) }, true);
    items = array(raw?.products).map(record).map((row, index) => {
      const albumId = scalar(row.albumId);
      return browseCard('wy', {
        id: albumId, kind: 'album', title: text(row.albumName), cover: image(row.coverUrl),
        subtitle: text(row.artistName), rankText: String(index + 1),
        salesText: optionalNumber(row.saleNum) == null ? '' : Number(row.saleNum).toLocaleString('en-US') + ' 张',
        action: albumId ? { type: 'album', id: albumId } : null,
      });
    });
    name = kind === 'albums' ? '数字专辑畅销榜' : '数字单曲榜';
    layout = 'album-ranking';
  } else if (kind === 'song-sales') {
    const raw = await c.wy('/api/single/sales-ranking/get', {}, true, { dataStatus: true });
    items = (await wyDetails(c, array(raw?.data?.itemList).map(row => scalar(row?.songId)).filter(Boolean)))
      .map(song => songCard('wy', song));
    name = '歌曲畅销指数榜';
  } else if (kind === 'user-recommendations') {
    const raw = await c.wy('/api/charts/user/rcmd/song/detail', { chartCode: 'USER_RCMD_SONG', period: '' }, true,
      { dataStatus: true });
    items = array(raw?.data?.charts).map(row => songCard('wy', wySong(row?.songData)));
    name = '全民热推榜';
  } else fail('UNSUPPORTED');
  return browsePage({
    platform: 'wy', id: chartId, title: name, chartKind: kind,
    count: items.length, total: items.length, more: false, continuation: null,
    sections: [browseSection({ id: chartId, title: name, layout, items })],
  });
}
