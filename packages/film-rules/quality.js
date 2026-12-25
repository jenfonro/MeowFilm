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
