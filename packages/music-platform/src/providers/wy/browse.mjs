// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 jenfonro and iWebPlus contributors; derived from iWebPlayer.
import { array, decodeJSON, first, image, images, input, number, optionalNumber, protocolInteger, record, scalar, text, wySong } from "../../model.mjs";
import { browseCard, browsePage, browseSection, browseTags, channelDescriptor, songCard } from "../../content.mjs";
import { fail } from "../../errors.mjs";
import { wyDetails } from "./details.mjs";
import { action, contentPage, nativeSong, roots, leaves, entryCard, discoveryCard, title, cover } from "./dsl.mjs";
import { wyCharts } from "./charts.mjs";

const nested = value => {
  if (typeof value !== 'string') return value;
  try { return decodeJSON(Buffer.from(value)); } catch { return null; }
};
const supportedChannel = kind => ['featured', 'cube', 'playlists', 'rankings', 'new-songs', 'artists', 'artist-activity', 'vip'].includes(kind);
const descriptor = row => channelDescriptor({ id: row.id, name: row.name, pageCode: row.pageCode ?? '',
  channelKind: row.kind, available: supportedChannel(row.kind), placement: row.placement ?? 'more' });

async function content(c, params, kind, target) {
  const prev = params.continuation ?? {}, cursor = scalar(prev.cursor) || '0';
  const body = { pageCode: kind === 'home' ? 'HOME_RECOMMEND_PAGE' : 'HOME_DISCOVERY_PAGE',
    cursor: protocolInteger(cursor), isFirstScreen: cursor === '0', pageStyleType: 'noCutBlock', refresh: false };
  for (const key of ['blockCodeOrderList', 'loadedPositionCodes']) if (text(prev[key])) body[key] = prev[key];
  const result = contentPage(await c.wy('/api/link/page/rcmd/resource/show', body, false, { dataStatus: true }), target, c, cursor);
  if (result.continuation) {
    const before = array(nested(prev.loadedPositionCodes)), after = array(nested(result.continuation.loadedPositionCodes));
    result.continuation.loadedPositionCodes = JSON.stringify([...new Set([...before, ...after])]);
  }
  return result;
}

async function directory(c) {
  return c.cached(['channel-directory'], async fc => {
    const raw = await fc.wy('/api/link/position/show/resource', { positionCode: 'music_top_tab_full' }, false, { dataStatus: true });
    const data = record(raw?.data ?? raw), scene = data.generalizedSceneShow ?? data;
    const source = first(scene.generalizedMap?.nowChannelItems, data.nowChannelItems, data.channels);
    const channels = array(source).map(record);
    const items = channels.map((row, index) => {
      const selected = action(first(row.url, row.action));
      const code = text(row.code);
      const kind = { chart: 'rankings', playlist: 'playlists', feature: 'featured',
        artist: 'artists', vip: 'vip', newsong: 'new-songs' }[code] ?? selected?.channel?.channelKind ?? 'unsupported';
      return { id: code || selected?.channel?.id || 'channel-' + index,
        name: code === 'playlist' ? '歌单广场' : title(row), kind, pageCode: selected?.channel?.pageCode ?? '' };
    });
    if (!items.some(row => row.id === 'artist')) items.push({ id: 'artist', name: '歌手', kind: 'artists' });
    return items;
  });
}

export const wyHome = (c, params) => {
  const previous = params.continuation ?? {};
  const continuation = { cursor: previous.cursor ?? '0',
    blockCodeOrderList: previous.blockCodeOrderList ?? '',
    loadedPositionCodes: previous.loadedPositionCodes ?? '' };
  return c.cached(['home', Boolean(params.featured), continuation],
    fc => content(fc, { continuation }, params.featured ? 'featured' : 'home',
      params.featured ? 'wy:featured' : 'wy:home'));
};

export async function wyChannels(c) {
  const primary = ['feature', 'playlist', 'chart', 'artist', 'vip', 'euro', 'djR', 'huayu', 'qingge', 'acg'];
  const items = await directory(c);
  return { platform: 'wy', items: [
    ...primary.flatMap(id => items.filter(row => row.id === id).map(row => descriptor({ ...row, placement: 'primary' }))),
    ...items.filter(row => !primary.includes(row.id)).map(descriptor),
  ] };
}

function rankings(raw, target) {
  const sections = [];
  for (const [index, group] of array(first(raw?.data, raw?.list)).map(record).entries()) {
    const items = array(group.list).map(record).map(row => {
      if (row.targetType === 'PLAYLIST') {
        const extracted = discoveryCard({ ...row, resourceType: 'playlist' });
        if (!extracted) return null;
        return { ...extracted.card, canPlay: row.canPlay == null || Boolean(row.canPlay) };
      }
      let chartKind = { DIGITAL_ALBUM: 'albums', USER_RCMD_SONG: 'user-recommendations' }[row.toplistCode] ?? '';
      try {
        const url = new URL(row.frontTargetUrl);
        if (url.protocol === 'https:' && url.hostname === 'music.163.com' && url.pathname === '/st/album/m/album/rank')
          chartKind = { 1: 'singles', 2: 'song-sales' }[url.searchParams.get('type')] ?? 'albums';
      } catch { /* Not a native destination. */ }
      return browseCard('wy', {
        id: scalar(row.toplistCode), title: title(row), cover: cover(row),
        kind: chartKind ? 'chart' : 'unsupported',
        action: chartKind ? { type: 'chart', id: chartKind } : null,
        preview: array(row.trackRankList).map(record).map(track => ({
          title: text(first(track.songName, track.itemName, track.title)),
          artist: text(track.artistName), cover: cover(track),
          rank: optionalNumber(track.rank), lastRank: optionalNumber(track.lastRank),
          song: first(track.trackId, track.songId) ? wySong({ ...track, id: first(track.trackId, track.songId),
            name: first(track.songName, track.itemName, track.title), picUrl: cover(track) }) : null,
        })),
        updateFrequency: text(row.updateFrequency), canPlay: false,
      });
    }).filter(Boolean);
    if (items.length) {
      const displayType = text(first(group.frontDisplayType, group.displayType)) || 'ONLY_COVER';
      sections.push(browseSection({
        id: `${target}:${text(group.categoryCode) || index}`,
        title: text(group.name),
        layout: displayType === 'TOP_3' ? 'ranking' : 'ranking-small',
        items,
      }));
    }
  }
  return browsePage({ platform: 'wy', id: target, sections, more: false, continuation: null });
}

function artistTags(selection) {
  const groups = { area: [[-1, '全部'], [7, '华语'], [96, '欧美'], [8, '日本'], [16, '韩国'], [0, '其他']],
    type: [[-1, '全部'], [1, '男歌手'], [2, '女歌手'], [3, '乐队组合']],
    initial: [[-1, '热门'], ...Array.from({ length: 26 }, (_, index) => [65 + index, String.fromCharCode(65 + index)]), [0, '#']] };
  return Object.entries(groups).flatMap(([group, values], index) => values.map(([value, name]) => {
    const next = [...selection]; next[index] = value;
    return { id: next.join(':'), name, group, selected: value === selection[index] };
  }));
}

function cube(raw, target, selectedTag, c) {
  const protocol = record(first(raw?.data?.pageProtocol, raw?.pageProtocol)), pages = array(protocol.pages);
  const groups = [], parents = new Map();
  function collect(node, parent) {
    node = record(node);
    if (['MusicGenreSongListItem', 'TabItem'].includes(node.componentName)) {
      groups.push(node); parents.set(node, parent); return;
    }
    for (const child of array(node.children)) collect(child, node);
  }
  for (const node of pages) collect(node, null);
  const groupId = row => text(row.id) || 'tab-' + groups.indexOf(row);
  const parent = parents.get(groups[0]), siblings = groups.filter(row => parents.get(row) === parent);
  const fallback = parent?.componentName === 'MusicGenreSongList' && !parent.props?.useNewTabBarStyle ?
    siblings[Math.floor(siblings.length / 2)] : siblings[0];
  const chosen = groups.find(row => groupId(row) === selectedTag) ?? groups.find(row => row.props?.isDefaultTab) ?? fallback;
  const pageSelectedTag = chosen ? groupId(chosen) : '';
  const pageTags = groups.map(row => ({ id: groupId(row), name: text(row.props?.title), selected: row === chosen })).filter(row => row.name);
  const sections = [];
  let feedRequest = null;

  function add(node, suffix, values, layout, heading = '', extra = {}) {
    const items = values.filter(Boolean);
    if (items.length) {
      sections.push(browseSection({
        id: `${target}:${text(node.id) || sections.length}:${suffix}`,
        title: heading, layout, items, ...extra,
      }));
    }
  }
  const componentCard = node => discoveryCard({ ...node.props,
    resourceType: node.componentName === 'Entrance' ? '' : text(node.componentName).toLowerCase() })?.card ?? null;

  function walk(node, heading = '') {
    node = record(node);
    if (groups.includes(node) && node !== chosen) return;
    const p = node.props ?? {}, children = array(node.children).map(record);
    if (p.songList?.ruleId != null) {
      feedRequest = {
        id: `${target}:feed:${text(node.id)}`,
        title: text(p.songList.title),
        ruleId: scalar(p.songList.ruleId),
        pointIds: array(p.songList.pointId).map(row => scalar(row?.id)).join(','),
        tabTagId: '',
        algTagIds: '',
      };
    }
    if (Array.isArray(p.carousel)) {
      add(node, 'banner', p.carousel.map(row => discoveryCard(row, { banner: true })?.card), 'banner');
      return;
    }
    if (Array.isArray(p.recommendModule)) {
      const tabs = p.recommendModule.map(record).map((group, i) => ({
        id: text(node.id) + ':group:' + i,
        name: text(group.title),
        selected: Boolean(group.isDefaultTab),
        items: array(group.modules).map((row, index) => {
          if (row == null) return null;
          row = record(row);
          const extracted = discoveryCard({ ...row, resourceType: row.type,
            ...(row.type === 'fm' && !row.mode && !row.ruleId && !row.tabTagId && !action(first(row.action, row.url, row.orpheus)) ?
              { tabTagId: p.tab } : {}) });
          return extracted ? entryCard(extracted.card, c, { key: `${target}:${text(node.id)}:entry:${i}:${index}` }) : null;
        }).filter(Boolean),
      })).filter(row => row.items.length);
      const tab = tabs.find(row => row.selected) ?? tabs[0];
      if (tab) {
        add(node, 'entries', tab.items, 'feature-rail', text(p.title),
          tabs.length > 1 ? { tabs: tabs.map(({ id, name, items }) => ({ id, name, items })), selectedTab: tab.id } : {});
      }
      return;
    }
    if (text(p.playlistIds)) {
      const names = text(p.titles).split(',');
      add(node, 'rankings', p.playlistIds.split(',').map((id, index) =>
        discoveryCard({ id, name: names[index] ?? '', resourceType: 'playlist' })?.card), 'ranked-songs', text(p.rankModuleTitle));
      return;
    }
    if (node.componentName === 'BillboardSingleSongList' && scalar(p.id)) {
      add(node, 'playlists', [discoveryCard({ id: p.id, name: p.cardTitle, subtitle: p.cardSubTitle, resourceType: 'playlist' })?.card],
        'playlist-rail', text(p.cardTitle));
      return;
    }
    if (p.albumData) {
      add(node, 'playlists', [discoveryCard({ ...p.albumData, resourceType: 'album' })?.card], 'playlist-rail', heading);
      return;
    }
    if (node.componentName === 'InfiniteScrollList') {
      const songs = [];
      function collectSongs(value) {
        value = record(value);
        if (value.componentName === 'Song') {
          const selected = componentCard(value);
          if (selected?.song) songs.push(selected);
        } else for (const child of array(value.children)) collectSongs(child);
      }
      for (const child of children.filter(row => ['Grid', 'Song'].includes(row.componentName))) collectSongs(child);
      feedRequest = null;
      add(node, 'songs', songs, 'song-list', text(p.listTitleStr));
      for (const child of children.filter(row => !['Grid', 'Song'].includes(row.componentName))) walk(child, heading);
      return;
    }
    if (['Grid', 'Scroll'].includes(node.componentName)) {
      const direct = ['Playlist', 'Song', 'Album', 'Entrance'];
      const cards = children.filter(row => direct.includes(row.componentName)).map(componentCard).filter(Boolean);
      add(node, 'songs', cards.filter(row => row.kind === 'song'), 'song-columns', heading);
      add(node, 'playlists', cards.filter(row => row.kind !== 'song'),
        node.componentName === 'Grid' ? 'playlist-grid' : 'playlist-rail', heading);
      for (const child of children.filter(row => !direct.includes(row.componentName))) walk(child);
      return;
    }
    for (const child of children) {
      if (child.componentName === 'Title') heading = text(first(child.props?.mainTitle, child.props?.title));
      else walk(child, heading);
    }
  }
  for (const node of pages) walk(node);
  return {
    page: browsePage({
      platform: 'wy', id: target, title: text(protocol.title), sections,
      tags: pageTags, selectedTag: pageSelectedTag, more: false, continuation: null,
    }),
    feedRequest,
  };
}

export function wyChannelPage(c, params) {
  const id = input(params.id), prev = record(params.continuation), selectedTag = text(params.tag ?? prev.tag ?? '');
  return c.cached(['channel', id, text(params.pageCode), selectedTag, prev], fc => readChannelPage(fc, params));
}

async function readChannelPage(c, params) {
  const id = input(params.id), prev = params.continuation ?? {}, selectedTag = params.tag ?? prev.tag ?? '';
  // A supplied descriptor already contains the real recipe selector; do not re-read its directory to prove it.
  const known = { feature: 'featured', featured: 'featured', chart: 'rankings', rankings: 'rankings',
    playlist: 'playlists', playlists: 'playlists', artist: 'artists', artists: 'artists', newsong: 'new-songs', 'new-songs': 'new-songs', vip: 'vip' };
  const channel = params.pageCode ? { id, name: text(params.name), kind: 'cube', pageCode: params.pageCode } :
    known[id] ? { id, name: text(params.name), kind: known[id] } : (await directory(c)).find(row => row.id === id);
  if (!channel) fail('NOT_FOUND');
  const target = 'wy:channel:' + id;
  let result;
  switch (channel.kind) {
    case 'featured': result = await content(c, params, 'featured', target); break;
    case 'rankings': result = rankings(await c.wy('/api/toplist/detail/v2', {}, true,
      { dataStatus: raw => first(raw.data) !== undefined || first(raw.list) === undefined }), target); break;
    case 'new-songs': {
      const raw = await c.wy('/api/v1/discovery/new/songs', { areaId: 0, total: true }, true, { dataStatus: true });
      result = browsePage({
        platform: 'wy', id: target, title: channel.name,
        sections: [browseSection({ id: `${target}:songs`, title: channel.name, layout: 'song-list',
          items: array(raw?.data).map(row => songCard('wy', wySong(row))) })],
        more: false, continuation: null,
      });
      break;
    }
    case 'playlists': {
      const tag = selectedTag || '推荐';
      result = contentPage(await c.wy('/api/playlist/square/block/page', { categoryName: tag, offset: 0, limit: 20,
        ...(prev.cursor == null ? {} : { cursor: scalar(prev.cursor) }) }, true, { dataStatus: true }), target, c, scalar(prev.cursor));
      result.tags = browseTags(['推荐', '官方', '华语', '摇滚', '民谣', '电子', '轻音乐'].map(name =>
        ({ id: name, name, group: 'playlist', selected: name === tag })));
      result.selectedTag = tag;
      if (result.continuation) result.continuation.tag = tag;
      break;
    }
    case 'artists': {
      const parts = input(selectedTag || '-1:-1:-1').split(':');
      if (parts.length !== 3) fail('INVALID_REQUEST');
      const values = parts.map(value => number(value, undefined, 'INVALID_REQUEST'));
      const [area, type, initial] = values, offset = number(prev.offset, 0, 'INVALID_REQUEST');
      const raw = await c.wy('/api/v1/artist/list', { area, type, initial, offset, limit: 40, total: true }, true,
        { dataStatus: raw => first(raw.data?.artists, raw.data?.more) !== undefined || first(raw.artists) === undefined });
      const data = record(raw?.data ?? raw), source = array(first(data.artists, raw?.artists)), more = Boolean(first(data.more, raw?.more));
      const items = source.map(record).map(row => {
        const artistId = scalar(first(row.id, row.artistId));
        return browseCard('wy', {
          id: artistId, kind: 'artist', title: title(row), cover: cover(row),
          subtitle: optionalNumber(first(row.musicSize, row.songCount)) == null ? '' : '单曲：' + first(row.musicSize, row.songCount),
          action: artistId ? { type: 'artist', id: artistId } : null,
        });
      });
      result = browsePage({
        platform: 'wy', id: target, title: channel.name,
        sections: [browseSection({ id: `${target}:artists`, title: '', layout: 'artist-grid', items })],
        tags: artistTags(values), selectedTag: values.join(':'), more,
        continuation: more ? { offset: offset + 40, tag: values.join(':') } : null,
      });
      break;
    }
    case 'cube': {
      const offset = number(prev.offset, 0, 'INVALID_REQUEST');
      const pageCode = input(channel.pageCode);
      const protocolRaw = await c.cached(['cube-protocol', pageCode], fc => fc.wy('/api/cube/render/page/protocol',
        { pageCode, scene: 'music' }, true,
        { dataStatus: raw => first(raw.data?.pageProtocol) !== undefined || first(raw.pageProtocol) === undefined }));
      const parsed = cube(protocolRaw, target, selectedTag, c);
      result = parsed.page;
      const feedRequest = parsed.feedRequest;
      if (feedRequest) {
        const ruleId = (offset > 0 && scalar(prev.ruleId)) || feedRequest.ruleId;
        const pointIds = offset > 0 && prev.pointIds != null ? text(prev.pointIds) : feedRequest.pointIds;
        const layoutTag = result.tags.some(row => row.id === selectedTag);
        const algTagIds = offset > 0 && prev.algTagIds != null ? text(prev.algTagIds) : (layoutTag ? '' : selectedTag);
        let feedTags = [];
        try {
          feedTags = await c.cached(['cube-feed-tags', ruleId], async fc => {
            const tagData = await fc.wy('/api/tag/tab/tags', { ruleId, ruleType: 1, tabTagId: '' }, false,
              { dataStatus: raw => first(raw.data?.algTagInfos) !== undefined || first(raw.algTagInfos) === undefined });
            return array(first(tagData?.data?.algTagInfos, tagData?.algTagInfos)).map(record).flatMap(row => array(row.children).length ?
              row.children.map(record).map(child => ({ id: scalar(child.algTagId), name: text(child.algTagName), group: text(row.algTagName) })) :
              [{ id: scalar(row.algTagId), name: text(row.algTagName), group: '' }]);
          });
        } catch (error) {
          c.signal.throwIfAborted();
          if (['AUTH_REQUIRED', 'AUTH_EXPIRED', 'INVALID_CREDENTIALS', 'CANCELLED', 'CLOSED', 'STALE_SESSION', 'TIMEOUT']
            .includes(c.errorCode(error))) throw error;
          // Filter metadata is optional; it is not authentication or song data.
        }
        if (feedTags.length) feedTags.unshift({ id: result.selectedTag, name: '全部歌曲', group: '' });
        const feedSelectedTag = feedTags.length ? (selectedTag || result.selectedTag) : '';
        if (offset > 0) result.sections = [];
        result.tags = browseTags([...result.tags, ...feedTags]);
        let feedItems = [], feedErrorCode = '';
        try {
          const feed = await c.wy('/api/tag/tab/alg/recommends', { ruleType: 1, ruleId, tabTagId: '',
            algTagIds, extMap: JSON.stringify({ pointIds }),
            limit: 30, offset, trialMode: 103, source: offset > 0 ? 'nextPage' : 'reset' }, false, { dataStatus: true });
          const data = record(feed?.data ?? feed);
          feedItems = array(data.songs).map(row => songCard('wy', wySong(row)));
          const more = Boolean(data.hasMore);
          result.more = more;
          result.continuation = more ? { offset: offset + 30, tag: selectedTag,
            ruleId, pointIds, algTagIds } : null;
        } catch (error) {
          c.signal.throwIfAborted();
          if (offset > 0 || ['AUTH_REQUIRED', 'AUTH_EXPIRED', 'INVALID_CREDENTIALS', 'CANCELLED', 'CLOSED', 'STALE_SESSION', 'TIMEOUT']
            .includes(c.errorCode(error))) throw error;
          feedErrorCode = c.errorCode(error);
          result.more = false; result.continuation = null;
        }
        result.sections.push(browseSection({
          id: feedRequest.id, title: feedRequest.title, layout: 'song-list',
          items: feedItems, tags: feedTags, selectedTag: feedSelectedTag, errorCode: feedErrorCode,
        }));
      }
      break;
    }
    case 'vip': {
      const sections = [];
      const reads = await Promise.allSettled([
        c.wy('/api/vipnewcenter/app/viptab/recommend/song/list', {}, false,
          { dataStatus: raw => first(raw.data?.songInfoList) !== undefined || text(raw.data?.title) !== '' || first(raw.songInfoList) === undefined }),
        c.wy('/api/toplist/detail/v2', {}, true,
          { dataStatus: raw => first(raw.data) !== undefined || first(raw.list) === undefined }),
      ]);
      c.signal.throwIfAborted();
      const failures = reads.filter(row => row.status === 'rejected');
      const fatal = failures.find(row => !['INVALID_RESPONSE', 'UPSTREAM_HTTP', 'UPSTREAM_ERROR', 'NETWORK_ERROR', 'NOT_FOUND']
        .includes(c.errorCode(row.reason)));
      if (fatal) throw fatal.reason;
      if (failures.length === reads.length) throw failures[0].reason;
      if (reads[0].status === 'fulfilled') {
        const raw = reads[0].value, data = record(raw?.data ?? raw);
        const items = array(first(data.songInfoList, raw?.songInfoList)).map(row => songCard('wy', wySong(row)));
        if (items.length) sections.push(browseSection({
          id: `${target}:recommend`, title: text(data.title) || '黑胶VIP 每日推荐', layout: 'vip-songs', items,
        }));
      } else {
        sections.push(browseSection({
          id: `${target}:recommend`, title: '黑胶VIP 每日推荐', layout: 'vip-songs', items: [],
          errorCode: c.errorCode(reads[0].reason),
        }));
      }
      if (reads[1].status === 'fulfilled') {
        const items = rankings(reads[1].value, target).sections.flatMap(row => row.items).filter(row => /^黑胶(?:SVIP|VIP)/i.test(row.title));
        if (items.length) sections.push(browseSection({
          id: `${target}:rankings`, title: '黑胶VIP 排行榜', layout: 'vip-ranked-songs', items,
        }));
      } else {
        sections.push(browseSection({
          id: `${target}:rankings`, title: '黑胶VIP 排行榜', layout: 'vip-ranked-songs', items: [],
          errorCode: c.errorCode(reads[1].reason),
        }));
      }
      result = browsePage({ platform: 'wy', id: target, sections, more: false, continuation: null });
      break;
    }
    default: fail('UNSUPPORTED');
  }
  result.channel = descriptor(channel); result.title ||= channel.name;
  return result;
}
