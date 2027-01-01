// Each function can also be serialized into the QuickJS rule kernel.
export function parseChineseNumeral(raw) {
  if (typeof raw !== 'string' || !raw) return 0;
  const value = raw.replace(/[０-９]/g, digit => String(digit.charCodeAt(0) - 0xff10));
  if (/^\d{1,2}$/.test(value)) return Number(value) > 0 && Number(value) <= 99 ? Number(value) : 0;
  if (!/^[零〇一二两三四五六七八九十百]+$/.test(value)) return 0;
  const digits = { 零: 0, 〇: 0, 一: 1, 二: 2, 两: 2, 三: 3, 四: 4, 五: 5, 六: 6, 七: 7, 八: 8, 九: 9 };
  let total = 0; let section = 0; let number = 0;
  for (const char of value) {
    if (char === '百') { section += (number || 1) * 100; number = 0; }
    else if (char === '十') { section += (number || 1) * 10; number = 0; }
    else number = digits[char];
  }
  total = section + number;
  return total > 0 && total <= 99 ? total : 0;
}

export function classifySiteContentKind(record) {
  if (!record || typeof record !== 'object') return null;
  for (const field of ['kind', 'contentKind', 'media_type', 'tmdbType', 'target_type']) {
    if (record[field] === 'movie' || record[field] === 'tv') return record[field];
  }
  const tags = [record.type_name, record.vod_class]
    .filter(value => typeof value === 'string')
    .flatMap(value => value.split(/[,，\s/|]+/).map(tag => tag.trim()).filter(Boolean));
  const movieType = /电影|剧场版|院线片|网络片|微电影|邵氏/;
  const exactMovieType = /^(?:动作|喜剧|爱情|科幻|恐怖|剧情|战争|悬疑|犯罪|奇幻|冒险|灾难|惊悚|武侠|古装|动画|理论|伦理|蓝光|4K)片$/;
  if (tags.some(tag => movieType.test(tag) || exactMovieType.test(tag))) return 'movie';
  if (tags.some(tag => /(电视剧|剧集|连续剧|国产剧|大陆剧|内地剧|港剧|港台剧|台剧|美剧|欧美剧|日剧|韩剧|日韩剧|泰剧|海外剧|动漫|国漫|日漫|番剧|短剧|爽剧|综艺|少儿)/.test(tag) || /剧$/.test(tag))) return 'tv';
  const remark = [record.vod_remarks, record.remark].filter(value => typeof value === 'string').join(' ');
  if (/(?:更新(?:至|到)?|更(?:至|到)?|全|共|第)\s*\d+\s*(?:集|话|期|回)|第\s*(?:0*[1-9]\d?|[一二三四五六七八九十两]+)\s*季|\bS\d{1,2}E\d{1,4}\b|连载中/i.test(remark)) return 'tv';
  return null;
}

export function parseStandardSeasonTitle(title) {
  const original = typeof title === 'string' ? title.trim() : '';
  const normalized = original
    .replace(/[\u00ad\u061c\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufeff]/g, ' ')
    .replace(/[０-９]/g, digit => String(digit.charCodeAt(0) - 0xff10))
    .replace(/[Ａ-Ｚａ-ｚ]/g, char => String.fromCharCode(char.charCodeAt(0) - 0xfee0))
    .replace(/\u3000/g, ' ');
  const pattern = /第\s*(0*[1-9]\d?|[一二两三四五六七八九十百零〇]+)\s*季|(?<![A-Za-z0-9])Season\s*0*([1-9]\d?)(?![A-Za-z0-9])|(?<![A-Za-z0-9])S\s*0*([1-9]\d?)(?![A-Za-z0-9])|(?:^|[\s（(\[【·•\-–—:：/|])0*([1-9]\d?)\s*季(?![度节])(?=$|[\s）)\]】·•\-–—:：/|])/gi;
  let match;
  while ((match = pattern.exec(normalized))) {
    const alternative = match[1] !== undefined ? 1 : match[2] !== undefined ? 2 : match[3] !== undefined ? 3 : 4;
    let tokenStart = match.index;
    let tokenEnd = match.index + match[0].length;
    if (alternative === 4 && match[0].length > 0 && /^[\s（(\[【·•\-–—:：/|]/.test(match[0])) tokenStart++;
    const prefix = normalized.slice(0, tokenStart);
    if (!/[\u4e00-\u9fffA-Za-z0-9]/.test(prefix)) continue;
    const numeric = match[1] ?? match[2] ?? match[3] ?? match[4];
    const season = /[一二两三四五六七八九十百零〇]/.test(numeric) ? parseChineseNumeral(numeric) : Number(numeric);
    if (!(season > 0 && season <= 99)) continue;

    let stripStart = tokenStart;
    const open = /[（(\[【]\s*$/.exec(normalized.slice(0, tokenStart));
    const closeFor = { '（': '）', '(': ')', '[': ']', '【': '】' };
    if (open) {
      const closeChar = closeFor[open[0][0]];
      const after = normalized.slice(tokenEnd);
      const trimmedAfter = after.trimStart();
      if (closeChar && trimmedAfter.startsWith(closeChar)) {
        stripStart -= open[0].length;
        const previous = normalized.slice(0, stripStart);
        const separators = /[\s·•\-–—:：/|]+$/.exec(previous);
        if (separators) stripStart -= separators[0].length;
        tokenEnd += after.length - trimmedAfter.length + closeChar.length;
      } else {
        continue;
      }
    } else {
      const separators = /[\s·•\-–—:：/|]+$/.exec(normalized.slice(0, stripStart));
      if (separators) stripStart -= separators[0].length;
    }
    const strippedTitle = (original.slice(0, stripStart) + original.slice(tokenEnd))
      .replace(/^[\s·•\-–—:：/|]+|[\s·•\-–—:：/|]+$/g, '')
      .replace(/\s+/g, ' ').trim();
    if (!/[\u4e00-\u9fffA-Za-z0-9]/.test(strippedTitle)) continue;
    return { season, strippedTitle, matched: true };
  }
  return { season: null, strippedTitle: original, matched: false };
}

export function stripDisplaySeasonTitle(title, { kind } = {}) {
  const raw = typeof title === 'string' ? title.trim() : '';
  if (kind === 'movie') return raw;
  const parsed = parseStandardSeasonTitle(raw);
  return parsed.matched ? parsed.strippedTitle : raw;
}

export function parseTrailingNumericSeasonCandidate(title) {
  const original = typeof title === 'string' ? title.trim() : '';
  if (!original || parseStandardSeasonTitle(original).matched) return null;
  let normalized = original.replace(/[！-～]/g, char => String.fromCharCode(char.charCodeAt(0) - 0xfee0)).replace(/\u3000/g, ' ');
  normalized = normalized.replace(/\s*(?:\([^()]*\)|（[^（）]*）|\[[^\[\]]*\]|【[^【】]*】)\s*$/, '');
  const match = /^(.*?)[\s·•\-–—:：]*0*([1-9]\d?)\s*$/.exec(normalized);
  if (!match) return null;
  const baseTitle = original.slice(0, match[1].length).replace(/[\s·•\-–—:：]+$/, '').trim();
  const season = Number(match[2]);
  if (!baseTitle || !/[\u4e00-\u9fffA-Za-z]/.test(baseTitle) || /[0-9０-９]$/.test(baseTitle) || /第$/.test(baseTitle) || /#$/i.test(baseTitle) || /(?<![A-Za-z])(?:No\.|Vol\.|EP|E)$/i.test(baseTitle) || season < 1 || season > 30) return null;
  return { baseTitle, baseKey: normalizeTitleKey(baseTitle), season };
}

export function resolveConsecutiveNumericSeasonSiblings(items, { contextTitles = [], tmdbItems = [] } = {}) {
  const rows = Array.isArray(items) ? items : [];
  const movieBaseKeys = new Set();
  const titleOf = item => typeof item?.rawTitle === 'string' ? item.rawTitle
    : typeof item?.title === 'string' ? item.title
      : typeof item?.name === 'string' ? item.name
        : typeof item?.raw?.vod_name === 'string' ? item.raw.vod_name
          : typeof item?.raw?.title === 'string' ? item.raw.title
            : typeof item?.raw?.name === 'string' ? item.raw.name : '';
  for (const item of [...rows, ...tmdbItems]) {
    const raw = item?.raw ?? item;
    if (classifySiteContentKind(raw) !== 'movie' && item?.contentKind !== 'movie' && item?.kind !== 'movie' && item?.tmdbType !== 'movie') continue;
    const title = titleOf(item);
    const key = normalizeTitleKey(title, 'movie');
    if (key) movieBaseKeys.add(key);
    const candidate = parseTrailingNumericSeasonCandidate(title);
    if (candidate) movieBaseKeys.add(candidate.baseKey);
  }
  const groupMap = new Map();
  const indexed = rows.map((item, index) => ({ item, index }));
  for (const title of contextTitles) indexed.push({ item: { rawTitle: title }, index: -1 });
  for (const { item, index } of indexed) {
    const raw = item?.raw ?? item;
    if (classifySiteContentKind(raw) === 'movie' || item?.contentKind === 'movie' || item?.kind === 'movie') continue;
    const candidate = parseTrailingNumericSeasonCandidate(titleOf(item));
    if (!candidate || movieBaseKeys.has(candidate.baseKey)) continue;
    const group = groupMap.get(candidate.baseKey) ?? [];
    group.push({ ...candidate, item, index });
    groupMap.set(candidate.baseKey, group);
  }
  const result = new Map();
  for (const group of groupMap.values()) {
    const nums = new Set(group.map(row => row.season));
    const confirmed = group.filter(row => nums.has(row.season - 1) || nums.has(row.season + 1));
    if (!confirmed.length) continue;
    const baseTitle = confirmed.map(row => row.baseTitle).sort((a, b) => a.length - b.length)[0];
    for (const row of confirmed) if (row.index >= 0) result.set(row.index, { baseTitle, baseKey: row.baseKey, season: row.season, item: row.item });
  }
  return result;
}

export function cleanKeywordFallback(title, kind, { stripTrailingDigits = false } = {}) {
  const raw = typeof title === 'string' ? title.trim() : '';
  const base = raw.replace(/[（(]\s*(?:18|19|20|21)\d{2}\s*[)）]\s*$/, '').trim();
  if (!base || kind === 'movie') return base;
  let clean = stripDisplaySeasonTitle(base, { kind: 'tv' }).replace(/(?<!新)年\s*番\s*(?:\d+|[０-９]+|[一二三四五六七八九十百千两零〇]+)?/gi, ' ').replace(/\s+/g, ' ').trim();
  if (!stripTrailingDigits) return clean;
  return clean || base;
}

export function normalizeTitleKey(value, kind, normalize = text => text) {
  if (typeof value !== 'string') return '';
  let text = normalize(value.trim()).replace(/[！-～]/g, char => String.fromCharCode(char.charCodeAt(0) - 0xfee0)).replace(/\u3000/g, ' ').replace(/[（(]\s*(?:18|19|20|21)\d{2}\s*[)）]\s*$/, '').trim();
  if (kind === 'tv') text = stripDisplaySeasonTitle(text, { kind: 'tv' }).replace(/(?<!新)年\s*番\s*(?:\d+|[一二三四五六七八九十百千两零〇]+)?/gi, ' ');
  return text.toLowerCase().replace(/[\u00ad\u0600-\u0605\u061c\u06dd\u070f\u0890-\u0891\u08e2\u180e\u200b-\u200f\u202a-\u202e\u2060-\u2064\u2066-\u206f\ufeff\ufff9-\ufffb\u{110bd}\u{110cd}\u{13430}-\u{1343f}\u{1bca0}-\u{1bca3}\u{1d173}-\u{1d17a}\u{e0001}\u{e0020}-\u{e007f}\s.\-_,，:：;；!！?？·•/\\|《》「」『』【】()（）]+/gu, '');
}

export function extractMaxEpisodeFromRemark(textValue) {
  const raw = typeof textValue === 'string' ? textValue.trim() : '';
  if (!raw) return 0;
  const mUp = /(?:更新至|更至|更)\s*(\d{1,5})\s*(?:集|话|回|期|EP|E)?/i.exec(raw);
  if (mUp?.[1]) return Number.parseInt(mUp[1], 10) || 0;
  const mRange = /(\d{1,4})\s*\/\s*(\d{1,4})/.exec(raw);
  if (mRange?.[1] && mRange?.[2]) {
    const left = Number.parseInt(mRange[1], 10) || 0;
    const right = Number.parseInt(mRange[2], 10) || 0;
    if (left > 0 && right >= left) return left;
  }
  const mFull = /(?:全|共)\s*(\d{1,4})\s*(?:集|话|回|期)/i.exec(raw);
  if (mFull?.[1]) return Number.parseInt(mFull[1], 10) || 0;
  return 0;
}
