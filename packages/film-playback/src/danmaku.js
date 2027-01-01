import { createTransport, loopbackHost } from '@meowfilm/runtime-bridge/transport';
import { fail, object, requireValue, text } from './identity.js';

function address(value) {
  const url = text(value?.url ?? value);
  if (!/^https?:\/\//i.test(url) || !URL.canParse(url)) return null;
  const headers = value.headers ?? value.header ?? {};
  const entries = object(headers) ? Object.entries(headers).filter(([name]) => name) : [];
  return { url, headers: Object.fromEntries(entries.map(([name, item]) => [name, String(item)])),
    format: ['xml', 'json'].includes(value.format) ? value.format : 'auto' };
}

function routes(descriptor) {
  return descriptor?.url ? [descriptor, ...(descriptor.alternatives ?? [])] : [];
}

function local({ url }) {
  return loopbackHost(new URL(url).hostname);
}

export function reusableDanmaku(descriptor) {
  return routes(descriptor).find(route => !local(route));
}

export function describeDanmaku(play) {
  const extra = play.extra;
  const value = play.danmaku ?? play.danmu ?? play.danmuku ?? extra?.danmaku;
  if (extra?.nodanmu === true || value == null || value === '') return { disabled: true };
  const rows = Array.isArray(value) ? value : [value];
  if (!rows.some(row => Array.isArray(row) || object(row) &&
      (row.p != null || row.timeMs != null || row.time != null || row.t != null || row.start != null))) {
    const [first, ...alternatives] = rows.map(address).filter(Boolean);
    if (first) return { disabled: false, ...first, ...(alternatives.length ? { alternatives } : {}) };
  }
  return { disabled: false, inlinePayload: value };
}

function decodeXML(content) {
  const entities = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'" };
  return content.replace(/&(amp|lt|gt|quot|apos|#\d+|#x[\da-f]+);/gi, (entity, name) => {
    const key = name.toLowerCase();
    if (!key.startsWith('#')) return entities[key];
    const code = Number(key.slice(1).replace(/^x/, '0x'));
    if (!Number.isInteger(code) || code < 0 || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) return entity;
    return String.fromCodePoint(code);
  });
}

function parseDanmakuXML(xml, append) {
  const tag = /<(\/?)([\w:.-]+)(?=[\s/>])((?:"[^"<]*"|'[^'<]*'|[^<>"'])*)>/y;
  const attribute = /\s+([^\s=]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/y;
  let parameters, parts;
  for (let position = 0; position < xml.length;) {
    const start = xml.indexOf('<', position);
    if (start < 0) break;
    if (parts && start > position) parts.push(decodeXML(xml.slice(position, start)));
    const cdata = xml.startsWith('<![CDATA[', start);
    const comment = xml.startsWith('<!--', start);
    if (cdata || comment || xml.startsWith('<?', start)) {
      const delimiter = cdata ? ']]>' : comment ? '-->' : '?>';
      const content = start + (cdata ? 9 : comment ? 4 : 2);
      const end = xml.indexOf(delimiter, content);
      if (end < 0) break;
      if (parts && cdata) parts.push(xml.slice(content, end));
      position = end + delimiter.length;
      continue;
    }
    tag.lastIndex = start;
    const match = tag.exec(xml);
    position = match ? tag.lastIndex : start + 1;
    if (!match || match[2].toLowerCase() !== 'd') continue;
    if (match[1] && parts) {
      const [time, mode,, color,,,,, weight] = parameters.split(',');
      append(time, mode, color, parts.join(''), weight, true);
    }
    parts = null;
    if (match[1] || match[3].endsWith('/')) continue;
    attribute.lastIndex = 0;
    let field;
    while ((field = attribute.exec(match[3]))) {
      if (field[1].toLowerCase() !== 'p') continue;
      parameters = field[2] ?? field[3];
      parts = [];
      break;
    }
  }
}

function modeOf(value, bili) {
  if (value === 'top' || value === 'bottom' || value === 'advanced') return value;
  const mode = Number(value);
  if (mode === (bili ? 5 : 1)) return 'top';
  if (mode === (bili ? 4 : 2)) return 'bottom';
  if (mode >= (bili ? 7 : 3)) return 'advanced';
  return 'scroll';
}

function parse(payload) {
  const items = [];
  function append(time, mode, color, content, weight, bili = false) {
    const timeMs = Math.round(Number(time) * 1000);
    if (!Number.isFinite(timeMs) || timeMs < 0 || !text(content)) return;
    const rgb = Number(String(color ?? '').replace(/^#/, '0x'));
    items.push({ timeMs, mode: modeOf(mode, bili),
      color: color != null && color !== '' && Number.isFinite(rgb) ? rgb & 0xffffff : 0xffffff,
      text: content, ...(weight != null && Number.isFinite(Number(weight)) ? { weight: Number(weight) } : {}) });
  }
  if (typeof payload === 'string' && payload.trimStart().startsWith('<')) {
    parseDanmakuXML(payload, append);
  } else {
    const value = typeof payload === 'string' ? JSON.parse(payload) : payload;
    const rows = value?.data?.danmu ?? value?.data?.danmuku ?? value?.danmuku ?? value?.danmaku ??
      value?.danmu ?? value?.data ?? value;
    requireValue(Array.isArray(rows), 'UPSTREAM_FORMAT');
    for (const row of rows) {
      if (Array.isArray(row)) {
        const [time, mode, color, author, message, weight] = row;
        append(time, mode, color, message ?? author, weight);
      } else if (object(row)) {
        const content = row.text ?? row.content ?? row.msg ?? row.m;
        if (typeof row.p === 'string') {
          const [time, mode, color] = row.p.split(',');
          append(time, mode, color, content, row.weight, true);
        } else {
          append(row.timeMs != null ? row.timeMs / 1000 : row.time ?? row.t ?? row.start,
            row.mode ?? row.type, row.color, content, row.weight);
        }
      }
    }
  }
  return items.sort((a, b) => a.timeMs - b.timeMs);
}

export function createDanmakuService({ data, get, debug }) {
  const transport = createTransport({ timeoutMs: 15_000, error: fail });
  async function load(descriptor, owns) {
    if (!descriptor || descriptor.disabled) return [];
    if (descriptor.inlinePayload != null) return parse(descriptor.inlinePayload);
    let failure;
    for (const { url, headers } of routes(descriptor)) {
      if (!owns()) return [];
      try {
        const response = await transport.request({ url, headers, follow: 5 });
        requireValue(response.status >= 200 && response.status < 300, 'UPSTREAM_HTTP');
        const items = parse(response.body.toString('utf8'));
        if (items.length) return items;
      } catch (error) {
        failure = error;
      }
    }
    if (failure) throw failure;
    return [];
  }
  async function read({ sessionId, occurrenceId, descriptor }) {
    requireValue(text(sessionId) && text(occurrenceId));
    const session = get(sessionId);
    const current = session.playback.current;
    requireValue(current?.occurrenceId === occurrenceId, 'STALE_SESSION');
    const receipt = { sessionId, occurrenceId, items: [] };
    const owns = () => session.playback.current === current && !session.playback.released;
    const original = current.descriptor?.danmaku;
    if (!original || original.disabled || current.candidate.share) return receipt;
    // The occurrence owns URLs and credentials. A client cannot redirect the fetch.
    if (descriptor?.url && original.url) requireValue(descriptor.url === original.url, 'STALE_SESSION');
    try {
      const cached = current.descriptor.routeCacheHit && original.inlinePayload == null;
      let recover = false;
      try {
        receipt.items = await load(original, owns);
        recover = cached && !receipt.items.length;
      } catch (error) {
        if (!cached && !routes(original).some(local)) throw error;
        recover = true;
      }
      if (recover && owns() && current.mediaResolved !== false) {
        const fresh = await data.resolve(current.candidate, { refresh: true, canSchedule: owns });
        if (owns()) {
          current.descriptor.danmaku = fresh.danmaku;
          if (current.play) current.play.danmaku = fresh.danmaku;
          receipt.items = await load(fresh.danmaku, owns);
        }
      }
    } catch (error) {
      debug?.emit({ level: 'warn', cat: 'film-playback', sub: 'film.play.danmaku',
        event: 'danmaku.load.error', data: { sessionId, occurrenceId }, error });
    }
    return receipt;
  }
  return { read, close: () => transport.close() };
}
