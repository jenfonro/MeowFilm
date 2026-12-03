// Each function can also be serialized into the QuickJS rule kernel.
export function cleanKeywordFallback(title, kind, { stripTrailingDigits = true } = {}) {
  const raw = typeof title === 'string' ? title.trim() : '';
  let base = raw.replace(/[（(]\s*(?:18|19|20|21)\d{2}\s*[)）]\s*$/, '').trim();
  if (!base || kind === 'movie') return base;
  base = base
    .replace(/第\s*(?:\d+|[０-９]+|[一二三四五六七八九十百千两零〇]+)\s*(?:季|部|篇)/gi, ' ')
    .replace(/(?:^|\s)(?:\d+|[０-９]+)\s*季(?![度节])/gi, ' ')
    .replace(/\b(?:s|season)\s*\d{1,3}\b/gi, ' ')
    .replace(/(?<!新)年\s*番\s*(?:\d+|[０-９]+|[一二三四五六七八九十百千两零〇]+)?/gi, ' ')
    .replace(/\s+/g, ' ').trim();
  if (!stripTrailingDigits) return base;
  return base.replace(/^(.*(?:[^A-Za-z0-9\s]|\s))\s*0*[1-9]\d?\s*$/, '$1').trim() || base || raw;
}

export function normalizeTitleKey(value, kind, normalize = text => text.normalize('NFKC')) {
  if (typeof value !== 'string') return '';
  let text = normalize(value.trim()).replace(/[（(]\s*(?:18|19|20|21)\d{2}\s*[)）]\s*$/, '').trim();
  if (kind === 'tv') {
    text = text
      .replace(/第\s*(?:\d+|[一二三四五六七八九十百千两零〇]+)\s*(?:季|部|篇)/gi, ' ')
      .replace(/\b(?:s|season)\s*\d{1,3}\b/gi, ' ')
      .replace(/(?<!新)年\s*番\s*(?:\d+|[一二三四五六七八九十百千两零〇]+)?/gi, ' ');
  }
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
