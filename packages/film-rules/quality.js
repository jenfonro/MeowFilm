// Single source of truth for film playback quality grade normalization.
export const SERVER_QUALITY_ORDER = Object.freeze(['8k', '4k_hdr', '4k_fps', '4k', '2k', '1080p', '720p']);
// Self-contained (no outer references) so it can be imported directly in Node
// and serialized into the QuickJS rule kernel by packages/film-playback/src/rules.js.
export function qualityKey(value) {
  if (typeof value !== 'string') return '';
  let text = '';
  for (const ch of value.trim()) {
    const unit = ch.charCodeAt(0);
    text += unit >= 65 && unit <= 90 ? String.fromCharCode(unit + 32) : ch;
  }
  if (/^4k[· _-]?hdr$/.test(text)) return '4k_hdr';
  if (/^4k[· _-]?(?:fps|60(?:fps|帧)?)$/.test(text)) return '4k_fps';
  if (text === '8k' || text === '4320p') return '8k';
  if (text === '4k' || text === '2160p' || text === 'uhd') return '4k';
  if (text === '2k' || text === '1440p' || text === 'qhd') return '2k';
  if (text === '1080p' || text === '1080i' || text === 'fhd') return '1080p';
  if (text === '720p' || text === 'hd') return '720p';
  return '';
}

export function formatQualityBadge(rawQuality) {
  if (typeof rawQuality !== 'string') return '';
  const text = rawQuality.trim();
  switch (text.toLowerCase()) {
    case '8k': return '8K';
    case '4k_hdr': return '4K·HDR';
    case '4k_fps': return '4K·60帧';
    case '4k': return '4K';
    case '2k': return '2K';
    case '1080p': return '1080P';
    case '720p': return '720P';
    default: return text;
  }
}

export function qualityBadgeFromDimensions(width, height) {
  const shortEdge = Math.min(width, height);
  return shortEdge >= 4000 ? '8K' : shortEdge >= 2000 ? '4K' : shortEdge >= 1440 ? '2K'
    : shortEdge >= 1080 ? '1080P' : shortEdge >= 720 ? '720P' : '';
}

function evaluateCandidateQuality(candidate) {
  const target = candidate && typeof candidate === 'object' ? candidate : {};
  const qk = qualityKey(target.quality);
  const hay = [target.name, target.displayName, target.rawName, target.fileName, target.quality]
    .filter(value => typeof value === 'string' && value.trim())
    .join(' ');
  let base = 0;
  if (qk === '8k' || /\b8k\b|4320p/i.test(hay)) base = 50;
  else if (qk === '4k_hdr' || qk === '4k_fps' || qk === '4k' || /(?:2160p|2160|4k|uhd)/i.test(hay)) base = 40;
  else if (qk === '2k' || /(?:^|[^a-z0-9])(?:2k|1440p|qhd)(?=$|[^a-z0-9])/i.test(hay)) base = 30;
  else if (qk === '1080p' || /(?:^|[^a-z0-9])(?:1080[pi]|fhd)(?=$|[^a-z0-9])/i.test(hay)) base = 20;
  else if (qk === '720p' || /(?:^|[^a-z0-9])720p(?=$|[^a-z0-9])/i.test(hay)) base = 10;
  else if (/(?:2160p|1080|720|8k|4k)/i.test(hay) ||
    /(?:bdrip|bluray|remux|web[- ]?dl|webrip|hdr|dv|dolby|原盘|蓝光|高码|超清|高清|臻彩|杜比|ddp|dd\+|e-?ac-?3|eac3)/i.test(hay)) base = 30;
  if (!base) return { tier: 0, total: 0 };
  const hasHdr = qk === '4k_hdr' || /\bhdr\b|hdr10|dolby\s*vision|\bdv\b|臻彩|杜比视界/i.test(hay);
  const hasFps60 = qk === '4k_fps' || Number(target.fps) >= 59 || /(?:^|[^a-z0-9])60\s*(?:fps|帧)(?=$|[^a-z0-9])/i.test(hay);
  const hasDdp = /\bddp\b|ddp\d(?:\.\d)?|dd\+|e-?ac-?3|eac3/i.test(hay);
  const tier = base + (hasHdr ? 4 : hasFps60 ? 2 : 0);
  const total = tier + (hasDdp ? 1 : 0);
  return { tier, total };
}

export function scoreCandidateQualityTier(candidate) {
  return evaluateCandidateQuality(candidate).tier;
}

export function scoreCandidateQuality(candidate) {
  return evaluateCandidateQuality(candidate).total;
}
