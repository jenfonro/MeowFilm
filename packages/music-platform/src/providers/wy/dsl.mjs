// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 jenfonro and iWebPlus contributors; derived from iWebPlayer.
// Data-only translation of the pinned discovery recipes; no URL/DSL execution.
import { array, decodeJSON, first, image, images, optionalNumber, record, scalar, text, wySong } from "../../model.mjs";
import { browseCard, browsePage, browseSection, channelDescriptor } from "../../content.mjs";

export const title = value => text(first(value?.name, value?.title, value?.uiElement?.mainTitle?.title));
export const cover = (value, banner = false) => images(
  ...(banner ? [value?.imageUrl, value?.uiElement?.image?.imageUrl,
    ...array(value?.uiElement?.images).flatMap(row => [row?.imageUrl, row?.url])] : []),
  value?.cover, value?.coverImg, value?.coverUrl, value?.picUrl, value?.coverImgUrl, value?.img1v1Url,
  value?.imageUrl, value?.background, value?.uiElement?.image?.imageUrl,
  ...array(value?.uiElement?.images).flatMap(row => [row?.imageUrl, row?.url]));
const nested = value => {
  if (typeof value !== 'string') return value;
  try { return decodeJSON(Buffer.from(value)); } catch { return null; }
};
const fmMode = value => ({ DEFAULT: 'default', FAMILIAR: 'familiar', EXPLORE: 'explore',
  PUZZLE: 'puzzle', PUZZLE_MODE_RCMD: 'puzzle', SCENE: 'scene', SCENE_RCMD: 'scene' })[text(value).toUpperCase()] ?? 'default';
const supportedChannel = kind => ['featured', 'cube', 'playlists', 'rankings', 'new-songs', 'artists', 'artist-activity', 'vip'].includes(kind);
const descriptor = row => channelDescriptor({
  id: row.id, name: row.name, pageCode: row.pageCode ?? '',
  channelKind: row.kind, available: supportedChannel(row.kind), placement: row.placement ?? 'more',
});

export function action(value) {
  const data = nested(value);
  if (data && typeof data === 'object') {
    if (data.type === 'resource' || data.type === 'play') {
      const kind = { song_list: 'playlist', list: 'playlist' }[data.params?.resourceType] ?? data.params?.resourceType;
      if (['song', 'playlist', 'album'].includes(kind) && scalar(data.params?.query))
        return { type: kind, id: scalar(data.params.query) };
    }
    const next = first(data.clickAction, data.url, data.targetUrl, data.urlAction?.url);
    return next ? action(next) : null;
  }
  if (!text(value)) return null;
  let url;
  try { url = new URL(value); } catch { return null; }
  if (url.protocol !== 'orpheus:') return null;
  const path = url.hostname + url.pathname, q = key => url.searchParams.get(key) ?? '';
  const match = /^(playlist|song|album)\/(.+)$/.exec(path);
  if (match) {
    try {
      const id = decodeURIComponent(match[2]);
      return id ? { type: match[1], id } : null;
    } catch { return null; }
  }
  if (['songrcmd', 'songrcmd/', 'nm/play/dailySong'].includes(path))
    return { type: 'daily', branch: first(q('tab'), q('type')) === 'style' ? 'style' : 'default' };
  if (['nm/luna/privatefm', 'privatefm', 'privatefm/'].includes(path))
    return { type: 'fm', mode: 'default', submode: '' };
  if (path === 'nm/play/similarFM') {
    const ids = nested(q('sourceId'));
    return Array.isArray(ids) ? { type: 'similar', sourceType: q('sourceType'),
      sourceIds: ids.map(scalar), sourceName: q('sourceName') } : null;
  }
  if (['rnpage', 'rnpage/'].includes(path)) {
    const component = q('component'), kinds = { 'rn-ranklist-homepage': 'rankings',
      'rn-playlist-square': 'playlists', 'rn-playlistsquare': 'playlists',
      'rn-vip-portal': 'vip', 'rn-music-homepage': 'featured' };
    if (component === 'cube-renderer-rn' && q('page'))
      return { type: 'channel', channel: channelDescriptor({ id: q('page'), channelKind: 'cube', pageCode: q('page') }) };
    if (kinds[component]) return { type: 'channel', channel: channelDescriptor({ id: kinds[component], channelKind: kinds[component] }) };
  }
  if (path === 'nm/mainTab/select' && q('tab') === 'music') {
    const id = scalar(first(q('musicTabCode'), q('subTab')));
    if (!id) return null;
    const channelKind = { feature: 'featured', playlist: 'playlists', chart: 'rankings',
      artist: 'artists', vip: 'vip', newsong: 'new-songs' }[id] ?? 'unsupported';
    return { type: 'channel', channel: channelDescriptor({ id, channelKind }) };
  }
  return null;
}

export function nativeSong(raw, resourceCover = '') {
  raw = record(raw);
  const s = record(first(raw.songInfo, raw.songData, raw.song, raw));
  return wySong({ ...s, id: first(s.id, s.songId, s.resourceId), name: first(s.name, s.title),
    artistName: first(s.artistName, s.subTitle),
    coverUrl: images(s.coverUrl, cover(s), resourceCover) });
}

function entryCard(card, c, { key, home = false } = {}) {
  const type = card.action?.type;
  const requiresAccount = type === 'daily' || type === 'heartbeat' || type === 'similar';
  const display = !requiresAccount || Boolean(c.account);
  const presentation = ['playlist', 'daily', 'album'].includes(type) ? 'preview' :
    type === 'similar' ? 'overlay' : ['fm', 'heartbeat'].includes(type) ? 'animated' : 'static';
  return {
    ...card,
    key: key || card.key,
    label: home ? (card.label || card.title) : '',
    presentation,
    requiresAccount,
    display,
    available: Boolean(type) && type !== 'unsupported' && display,
    errorCode: display ? '' : 'AUTH_REQUIRED',
  };
}

export function discoveryCard(r, { banner = false, blockCode = '', entrance = false } = {}) {
  if (!r || typeof r !== 'object') return null;
  const ext = r.resourceExtInfo ?? {}, play = nested(r.playBtnData);
  const kind = text(first(r.resourceType, r.targetType, r.type, r.creativeType)).toLowerCase();
  if (/video|podcast|voice|djradio|djprogram|mv/.test(kind)) return null;
  const declared = action(first(r.action, r.url, r.orpheus, r.clickAction)) ?? action(play?.detailUrl);
  const id = scalar(first(r.rankId, r.resourceId, r.id, r.resource));
  const rawSubTitle = text(first(r.subTitle, r.subtitle, r.uiElement?.subTitle?.title));
  let cardTitle = title(r), cardSubtitle = rawSubTitle, contextText = '';
  const singleLine = text(r.singleLineTitle);
  const swapEntrance = (entrance || blockCode === 'PAGE_RECOMMEND_COMBINATION' || blockCode === 'PAGE_RECOMMEND_RADAR') &&
    kind !== 'dragon_ball' && Boolean(cardSubtitle) && !(kind === 'dailysongs' && r.dayOfMonth != null);
  if (singleLine || swapEntrance) {
    const context = cardTitle;
    cardTitle = kind === 'dailysongs' && r.dayOfMonth != null ? cardTitle.split(/\s*\|\s*/)[0] :
      cardSubtitle || cardTitle;
    contextText = context === cardTitle ? '' : context;
    cardSubtitle = singleLine || contextText;
  }
  const missingEntryTitle = entrance && kind === 'toplist' && Boolean(singleLine) && !rawSubTitle;
  const base = {
    id, title: cardTitle, subtitle: cardSubtitle, contextText, cover: cover(r, banner),
    badge: text(array(r.tags)[0]), engine: 'Netease',
  };
  const wrap = (card, toplist = false) => ({ card, toplist, missingEntryTitle });

  if (kind === 'similarsong' || kind === 'similarartist' || declared?.type === 'similar') {
    return declared?.type === 'similar'
      ? wrap(browseCard('wy', { ...base, kind: 'similar', action: declared }))
      : wrap(browseCard('wy', { ...base, kind: 'unsupported', action: null }));
  }
  if (kind === 'star' || r.lunaItemType === 'heartRcmd') {
    const rawSong = first(ext.songData, ext.song, r.songData, r.songInfo);
    const songId = rawSong ? nativeSong(rawSong, cover(r)).sources[0]?.musicInfo?.songmid : '';
    return wrap(browseCard('wy', {
      ...base, kind: 'heartbeat',
      action: { type: 'heartbeat', entry: 'favorites', ...(songId ? { songId } : {}) },
    }));
  }
  if (ext.songData || ext.song || r.songData || r.songInfo || kind === 'song' || declared?.type === 'song') {
    const rawSong = first(ext.songData, ext.song, r.songData, r.songInfo) ?? { ...r, id: declared?.id ?? id };
    const normalized = nativeSong(rawSong, cover(r));
    const songId = normalized.sources[0]?.musicInfo.songmid ?? '';
    const source = action(play?.detailUrl);
    return wrap(browseCard('wy', {
      ...base,
      id: songId,
      kind: 'song',
      title: !banner && !base.title ? normalized.title : base.title,
      subtitle: !banner && !base.subtitle ? normalized.artist : base.subtitle,
      cover: !banner && !base.cover ? normalized.cover_url : base.cover,
      song: normalized,
      playbackSource: source?.type === 'playlist' ? source : null,
      action: songId ? { type: 'song', id: songId } : null,
    }));
  }
  if (kind === 'dailysongs' || declared?.type === 'daily') {
    return wrap(browseCard('wy', {
      ...base, kind: 'daily', dayOfMonth: optionalNumber(r.dayOfMonth),
      action: { type: 'daily', branch: declared?.branch ?? 'default' },
    }));
  }
  if (kind === 'fm' || declared?.type === 'fm') {
    const coverLabel = text(r.fmLogoTextContent);
    const explicitMode = text(r.mode) || declared?.mode, explicitSubmode = text(first(r.subMode, r.submode)) || declared?.submode || '';
    const fmAction = !explicitMode && !explicitSubmode && (scalar(r.ruleId) || scalar(r.tabTagId))
      ? { type: 'fm', provider: 'rule', ruleId: scalar(r.ruleId), tabTagId: scalar(r.tabTagId), sourceName: coverLabel || base.title }
      : { type: 'fm', mode: fmMode(explicitMode), submode: explicitSubmode };
    return wrap(browseCard('wy', { ...base, kind: 'fm', coverLabel, action: fmAction }));
  }
  if (['playlist', 'play_list', 'song_list', 'list', 'scroll_playlist', 'toplist'].includes(kind) || declared?.type === 'playlist') {
    const isToplist = kind === 'toplist';
    const playCount = optionalNumber(r.playCount);
    const pid = declared?.id ?? id;
    if (!pid) {
      const ids = first(play?.playAction?.songIds, r.songIds);
      if (!Array.isArray(ids) || !ids.length) {
        return wrap(browseCard('wy', {
          ...base, playCount, kind: isToplist ? 'unsupported' : 'playlist', action: null,
        }), isToplist);
      }
      return wrap(browseCard('wy', {
        ...base, id: 'songs:' + scalar(r.resourceId), engine: 'NeteaseCollection',
        kind: 'song-collection', count: ids.length, playCount,
        action: { type: 'song-collection', ids: ids.map(scalar) },
      }), isToplist);
    }
    let cardCover = base.cover, decoration = '';
    if (!banner && (r.coverType === 'ALBUM_LOGO' || !cardCover)) {
      for (const value of [r.action, r.url, play?.detailUrl]) {
        try {
          const url = new URL(value), supplied = image(url.searchParams.get('coverUrl'));
          if (url.protocol === 'orpheus:' && url.hostname === 'playlist' && supplied && supplied !== cardCover) {
            if (r.coverType === 'ALBUM_LOGO') decoration = cardCover;
            cardCover = supplied;
            break;
          }
        } catch { /* No optional cover decoration. */ }
      }
    }
    const preview = array(first(r.rankItems, r.trackRankList)).map(record).map(row => ({
      id: scalar(first(row.trackId, row.songId)),
      title: text(first(row.songName, row.title)),
      artist: text(first(row.artistName, row.subTitle)),
      cover: cover(row),
      rank: optionalNumber(row.rank),
      lastRank: optionalNumber(row.lastRank),
      song: first(row.trackId, row.songId) ? wySong({ ...row, id: first(row.trackId, row.songId),
        name: first(row.songName, row.title), artistName: first(row.artistName, row.subTitle), picUrl: cover(row) }) : null,
    }));
    return wrap(browseCard('wy', {
      ...base, id: pid, kind: 'playlist', cover: cardCover, decoration,
      coverRef: !banner ? { kind: 'playlist', id: pid } : null,
      count: optionalNumber(first(r.trackCount, r.songCount, ext.songCount)),
      playCount, creator: text(r.creator?.nickname), preview,
      songCover: image(r.songCoverImgUrl), updateFrequency: text(r.updateFrequency),
      action: { type: 'playlist', id: pid },
    }), isToplist);
  }
  if (['album', 'digitalbum', 'digitalalbum'].includes(kind) || declared?.type === 'album') {
    const albumId = declared?.id ?? id;
    return wrap(browseCard('wy', {
      ...base, id: albumId, kind: 'album', engine: 'NeteaseAlbum',
      count: optionalNumber(r.songCount),
      action: albumId ? { type: 'album', id: albumId } : null,
    }));
  }
  if (declared?.type === 'channel') {
    return wrap(browseCard('wy', { ...base, id: declared.channel.id, kind: 'channel', action: declared }));
  }
  if (kind === 'dragon_ball') {
    const selected = action(first(r.uiElement?.mainTitle?.action, r.action));
    if (selected) {
      const selectedId = selected.id || selected.channel?.id || id;
      return wrap(browseCard('wy', {
        ...base, id: selectedId, kind: selected.type,
        coverRef: !banner && selected.type === 'playlist' && selectedId ? { kind: 'playlist', id: selectedId } : null,
        action: selected,
      }));
    }
  }
  return wrap(browseCard('wy', { ...base, kind: 'unsupported', action: null }));
}
// The browse adapter consumes these data-only helpers while translating the
// provider's discovery DSL into the shared browse contract.
export function* leaves(node) {
  if (Array.isArray(node)) { for (const child of node) yield* leaves(child); return; }
  if (!node || typeof node !== 'object') return;
  if (node.resourceType != null || node.songInfo || node.songData || node.resourceExtInfo?.songData ||
      node.targetType != null || node.action && node.resourceId != null) { yield node; return; }
  for (const [key, value] of Object.entries(node))
    if (!['playBtn', 'playBtnData', 'playAll', 'playAction', 'clickAction', 'log', 'track', 'crossPlatformConfig',
      'dataGroupResourceList', 'commonResourceList'].includes(key)) yield* leaves(value);
}
export function roots(value) {
  const data = nested(value);
  if (!data || typeof data !== 'object') return [];
  if (data.blockResource) return [data.blockResource];
  if (data.content?.items || data.resources || data.items) return [data];
  const candidates = Object.values(data).filter(value => value && typeof value === 'object' && !Array.isArray(value));
  const selected = candidates.filter(value => value.blockResource || value.header || value.block || value.resources || value.items || value.content?.items);
  return selected.map(value => value.blockResource ?? value);
}
export function contentPage(raw, target, c, cursor = '') {
  const data = record(raw?.data ?? raw), blocks = array(data.blocks).map(record);
  const home = target === 'wy:home', isHomeOp = home || target === 'wy:featured';
  const featureItems = [], pendingEntryTitles = [], sections = [], occurrences = new Map();
  const isEntranceLeaf = value => {
    if (!value || typeof value !== 'object') return false;
    const ext = value.resourceExtInfo ?? {}, play = nested(value.playBtnData);
    const kind = text(first(value.resourceType, value.targetType, value.type, value.creativeType)).toLowerCase();
    if (/video|podcast|voice|djradio|djprogram|mv/.test(kind)) return false;
    const declared = action(first(value.action, value.url, value.orpheus, value.clickAction)) ?? action(play?.detailUrl);
    if (kind === 'similarsong' || kind === 'similarartist' || declared?.type === 'similar') return declared?.type === 'similar';
    if (kind === 'star' || value.lunaItemType === 'heartRcmd') return true;
    if (ext.songData || ext.song || value.songData || value.songInfo || kind === 'song' || declared?.type === 'song') return false;
    if (kind === 'dailysongs' || declared?.type === 'daily') return true;
    if (kind === 'fm' || declared?.type === 'fm') return true;
    return value.resourceType === 'dragon_ball' || kind === 'dragon_ball';
  };
  blocks.forEach((block, bi) => {
    const code = text(first(block.positionCode, block.blockCode, block.code, block.id)) || 'block-' + bi;
    const nth = occurrences.get(code) ?? 0; occurrences.set(code, nth + 1);
    const base = `${target}:${code}:${scalar(first(block.id, block.channelCode)) || cursor || 'root'}:${nth}`;
    const groups = block.dslData ? roots(block.dslData) : [block];
    groups.forEach((group, ri) => {
      const native = block.dslData ? [...leaves(group)] : array(block.creatives).flatMap(creative =>
        creative == null ? [] : array(creative.resources).length ?
          creative.resources.flatMap(value => value == null ? [] : [{ ...creative, ...value, creativeType: creative.creativeType }]) :
          [{ ...creative, resourceId: creative.creativeId }]);
      const banner = /BANNER|CAROUSEL/i.test(text(block.showType));
      const entrance = !banner && (native.some(isEntranceLeaf) || nested(block.dslData)?.dslShowTitle === false && !text(block.showType).startsWith('PLAYLIST_SQUARE_'));
      const items = native.map(value => discoveryCard(value, { banner, blockCode: code, entrance })).filter(Boolean);
      if (entrance && !banner) {
        items.forEach((item, index) => {
          const card = entryCard(item.card, c, { key: `${base}:entry:${ri}:${index}`, home: isHomeOp });
          featureItems.push(card);
          if (item.missingEntryTitle && card.id) pendingEntryTitles.push(card);
        });
        return;
      }
      const gridLayout = /MULTI.*GRID|FLAT|GRID/i.test(text(block.showType)) ? 'playlist-grid' : 'playlist-rail';
      let run, runLayout;
      for (const item of items) {
        const nextLayout = banner ? 'banner' : item.card.kind === 'song' ? 'song-columns' : item.toplist ? 'ranking-small' : gridLayout;
        if (!run || runLayout !== nextLayout) {
          const heading = block.hideTitle ? '' : text(first(group.title, group.header?.title, group.block?.title,
            block.uiElement?.subTitle?.title, block.uiElement?.mainTitle?.title));
          runLayout = nextLayout;
          run = { id: `${base}:${ri}:${sections.length}`, title: home && code === 'PAGE_RECOMMEND_MY_SHEET' &&
            (nextLayout === 'playlist-rail' || nextLayout === 'playlist-grid') ? '最近常听' : heading,
            layout: nextLayout, items: [], action: action(first(group.action, group.header?.action)) };
          sections.push(run);
        }
        run.items.push(item.card);
      }
    });
  });
  if (pendingEntryTitles.length) {
    const knownTitles = new Map();
    for (const section of sections) {
      for (const item of section.items) {
        if (item.kind === 'playlist' && item.id && item.title && !knownTitles.has(item.id))
          knownTitles.set(item.id, item.title);
      }
    }
    for (const card of pendingEntryTitles) {
      const resolved = knownTitles.get(card.id);
      if (!resolved || resolved === card.title) continue;
      card.contextText = card.title;
      card.title = resolved;
      if (isHomeOp) card.label = resolved;
    }
  }
  const finalSections = [
    ...(featureItems.length ? [browseSection({ id: `${target}:entries`, title: '', layout: 'feature-rail', items: featureItems })] : []),
    ...sections.map(row => browseSection(row)),
  ];
  const more = Boolean(data.hasMore);
  const continuation = more && scalar(data.cursor) ? { cursor: scalar(data.cursor),
    blockCodeOrderList: scalar(data.blockCodeOrderList),
    loadedPositionCodes: JSON.stringify(blocks.map(row => text(row.positionCode)).filter(Boolean)) } : null;
  return browsePage({ platform: 'wy', id: target, sections: finalSections, more, continuation });
}
export { entryCard };
