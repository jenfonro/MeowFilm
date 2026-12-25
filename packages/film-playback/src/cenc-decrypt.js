import { createDecipheriv } from 'node:crypto';
import { parseJSONText } from '@meowfilm/runtime-bridge/json';

function failure(code = 'MEDIA_CENC_INVALID') {
  return Object.assign(new Error(code), { code });
}

function readU16(bytes, offset) {
  if (offset < 0 || offset + 2 > bytes.length) throw failure();
  return bytes.readUInt16BE(offset);
}

function readU32(bytes, offset) {
  if (offset < 0 || offset + 4 > bytes.length) throw failure();
  return bytes.readUInt32BE(offset);
}

function readI32(bytes, offset) {
  if (offset < 0 || offset + 4 > bytes.length) throw failure();
  return bytes.readInt32BE(offset);
}

function readU64(bytes, offset) {
  if (offset < 0 || offset + 8 > bytes.length) throw failure();
  const value = bytes.readBigUInt64BE(offset);
  if (value > BigInt(Number.MAX_SAFE_INTEGER)) throw failure();
  return Number(value);
}

function typeAt(bytes, offset) {
  if (offset < 0 || offset + 4 > bytes.length) throw failure();
  return bytes.toString('latin1', offset, offset + 4);
}

function setType(bytes, offset, type) {
  if (offset < 0 || offset + 4 > bytes.length || type.length !== 4) throw failure();
  bytes.write(type, offset, 4, 'latin1');
}

function boxes(bytes, start = 0, end = bytes.length) {
  const result = [];
  let offset = start;
  while (offset < end) {
    if (offset + 8 > end) throw failure();
    const shortSize = readU32(bytes, offset);
    const headerSize = shortSize === 1 ? 16 : 8;
    const size = shortSize === 1 ? readU64(bytes, offset + 8) : shortSize === 0 ? end - offset : shortSize;
    if (size < headerSize || !Number.isSafeInteger(offset + size) || offset + size > end) throw failure();
    result.push({ type: typeAt(bytes, offset + 4), start: offset, size, headerSize,
      dataStart: offset + headerSize, end: offset + size });
    offset += size;
  }
  if (offset !== end) throw failure();
  return result;
}

function one(rows, type) { return rows.find(row => row.type === type) ?? null; }
function many(rows, type) { return rows.filter(row => row.type === type); }
function fullFlags(bytes, box) {
  if (!box || box.dataStart + 4 > box.end) throw failure();
  return { version: bytes[box.dataStart], flags: bytes.readUIntBE(box.dataStart + 1, 3) };
}

function decode16(value, allowUuid = false) {
  if (typeof value !== 'string') throw failure('MEDIA_INPUT_INVALID');
  let text = value.trim();
  if (allowUuid && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(text))
    text = text.replaceAll('-', '');
  if (/^[0-9a-f]{32}$/i.test(text)) return Buffer.from(text, 'hex');
  if (!/^(?:[A-Za-z0-9+/]{22}|[A-Za-z0-9_-]{22})(?:==)?$/.test(text))
    throw failure('MEDIA_INPUT_INVALID');
  const bytes = Buffer.from(text.slice(0, 22).replaceAll('-', '+').replaceAll('_', '/') + '==', 'base64');
  const standard = bytes.toString('base64');
  const base64url = standard.replaceAll('+', '-').replaceAll('/', '_');
  if (bytes.length !== 16 || ![standard, standard.slice(0, 22), base64url, base64url.slice(0, 22)].includes(text))
    throw failure('MEDIA_INPUT_INVALID');
  return bytes;
}

export function parseClearKeys(drm) {
  const forms = ['clearKeys', 'keys', 'key'].filter(field => Object.hasOwn(drm, field));
  if (forms.length !== 1) throw failure('MEDIA_INPUT_INVALID');
  const [form] = forms;
  const value = drm[form];
  const keys = new Map();
  const add = (kid, key) => {
    const id = decode16(kid, true).toString('hex');
    if (keys.has(id)) throw failure('MEDIA_INPUT_INVALID');
    keys.set(id, decode16(key));
  };
  const addJWK = rows => {
    if (!Array.isArray(rows)) throw failure('MEDIA_INPUT_INVALID');
    for (const row of rows) {
      if (row?.kty !== 'oct') throw failure('MEDIA_INPUT_INVALID');
      add(row.kid, row.k);
    }
  };
  if (form === 'clearKeys') {
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw failure('MEDIA_INPUT_INVALID');
    for (const [kid, key] of Object.entries(value)) add(kid, key);
  } else if (form === 'keys') {
    addJWK(value);
  } else {
    if (typeof value !== 'string') throw failure('MEDIA_INPUT_INVALID');
    const raw = value.trim();
    if (raw.startsWith('{')) {
      let document;
      try { document = parseJSONText(raw); } catch { throw failure('MEDIA_INPUT_INVALID'); }
      addJWK(document.keys);
    } else {
      for (const pair of raw.split(',')) {
        const fields = pair.split(':');
        if (fields.length !== 2) throw failure('MEDIA_INPUT_INVALID');
        add(fields[0], fields[1]);
      }
    }
  }
  if (!keys.size) throw failure('MEDIA_INPUT_INVALID');
  return keys;
}

function parseTenc(bytes, box) {
  const { version } = fullFlags(bytes, box);
  const field = box.dataStart + 8;
  if (![0, 1].includes(version) || field + 16 > box.end) throw failure();
  const pattern = bytes[box.dataStart + 5];
  const protectedContent = bytes[box.dataStart + 6];
  const ivSize = bytes[box.dataStart + 7];
  if (protectedContent !== 1 || ![0, 8, 16].includes(ivSize)) throw failure('MEDIA_CENC_UNSUPPORTED');
  if (version === 1 && pattern !== 0) throw failure('MEDIA_CENC_UNSUPPORTED');
  let constantIV;
  if (ivSize === 0) {
    const sizeOffset = field + 16;
    if (sizeOffset + 1 > box.end) throw failure('MEDIA_CENC_UNSUPPORTED');
    const size = bytes[sizeOffset];
    if (![8, 16].includes(size) || sizeOffset + 1 + size > box.end) throw failure('MEDIA_CENC_UNSUPPORTED');
    constantIV = Buffer.from(bytes.subarray(sizeOffset + 1, sizeOffset + 1 + size));
  }
  return { ivSize, kid: bytes.toString('hex', field, field + 16),
    constantIV,
    cryptByteBlock: version === 1 ? pattern >> 4 : 0,
    skipByteBlock: version === 1 ? pattern & 15 : 0 };
}

function parseSampleEntry(bytes, stsd) {
  if (!stsd || stsd.dataStart + 8 > stsd.end || readU32(bytes, stsd.dataStart + 4) < 1) throw failure();
  const entry = boxes(bytes, stsd.dataStart + 8, stsd.end)[0];
  if (!entry || !['encv', 'enca'].includes(entry.type)) return null;
  const childStart = entry.dataStart + (entry.type === 'encv' ? 78 : 28);
  const children = boxes(bytes, childStart, entry.end);
  const sinf = one(children, 'sinf');
  if (!sinf) throw failure();
  const sinfChildren = boxes(bytes, sinf.dataStart, sinf.end);
  const frma = one(sinfChildren, 'frma'), schm = one(sinfChildren, 'schm'), schi = one(sinfChildren, 'schi');
  if (!frma || frma.dataStart + 4 > frma.end || !schm || schm.dataStart + 8 > schm.end || !schi) throw failure();
  const clearType = typeAt(bytes, frma.dataStart);
  const scheme = typeAt(bytes, schm.dataStart + 4);
  if (scheme !== 'cenc') throw failure(`MEDIA_CENC_UNSUPPORTED_SCHEME_${scheme}`);
  const tenc = one(boxes(bytes, schi.dataStart, schi.end), 'tenc');
  return { entry, sinf, clearType, scheme, ...parseTenc(bytes, tenc) };
}

function parseTrackId(bytes, trak) {
  const tkhd = one(boxes(bytes, trak.dataStart, trak.end), 'tkhd');
  const { version } = fullFlags(bytes, tkhd);
  const offset = tkhd.dataStart + (version === 1 ? 20 : 12);
  const id = readU32(bytes, offset);
  if (!id) throw failure();
  return id;
}

function parseStsz(bytes, box) {
  if (!box || box.dataStart + 12 > box.end) throw failure();
  const constant = readU32(bytes, box.dataStart + 4), count = readU32(bytes, box.dataStart + 8);
  if (count > 10_000_000) throw failure('MEDIA_CENC_LIMIT');
  if (constant) return new Uint32Array(count).fill(constant);
  const offset = box.dataStart + 12;
  if (offset + count * 4 > box.end) throw failure();
  const sizes = new Uint32Array(count);
  for (let index = 0; index < count; index++) sizes[index] = readU32(bytes, offset + index * 4);
  return sizes;
}

function parseChunkOffsets(bytes, box) {
  if (!box || box.dataStart + 8 > box.end) throw failure();
  const count = readU32(bytes, box.dataStart + 4), width = box.type === 'co64' ? 8 : 4;
  const start = box.dataStart + 8;
  if (start + count * width > box.end) throw failure();
  const offsets = width === 8 ? new Float64Array(count) : new Uint32Array(count);
  for (let index = 0; index < count; index++) offsets[index] = width === 8
    ? readU64(bytes, start + index * width) : readU32(bytes, start + index * width);
  return offsets;
}

function parseStsc(bytes, box) {
  if (!box || box.dataStart + 8 > box.end) throw failure();
  const count = readU32(bytes, box.dataStart + 4), start = box.dataStart + 8;
  if (!count || start + count * 12 > box.end) throw failure();
  return Array.from({ length: count }, (_, index) => ({
    firstChunk: readU32(bytes, start + index * 12), samplesPerChunk: readU32(bytes, start + index * 12 + 4),
  }));
}

function sampleOffsets(sizes, chunkOffsets, stsc, length) {
  const result = [];
  let sample = 0;
  for (let chunk = 0; chunk < chunkOffsets.length; chunk++) {
    let mapping = stsc[0];
    for (let index = 1; index < stsc.length && stsc[index].firstChunk <= chunk + 1; index++) mapping = stsc[index];
    if (!mapping?.samplesPerChunk) throw failure();
    let cursor = chunkOffsets[chunk];
    for (let index = 0; index < mapping.samplesPerChunk && sample < sizes.length; index++, sample++) {
      const size = sizes[sample];
      if (cursor < 0 || cursor + size > length) throw failure();
      result.push(cursor);
      cursor += size;
    }
  }
  if (sample !== sizes.length) throw failure();
  return result;
}

function parseSenc(bytes, box, sampleCount, protection) {
  if (!box || box.dataStart + 8 > box.end) throw failure();
  const { flags } = fullFlags(bytes, box), count = readU32(bytes, box.dataStart + 4);
  if (count !== sampleCount) throw failure();
  const subsampled = (flags & 2) !== 0, result = [];
  let cursor = box.dataStart + 8;
  for (let index = 0; index < count; index++) {
    if (cursor + protection.ivSize > box.end) throw failure();
    const iv = protection.ivSize ? Buffer.from(bytes.subarray(cursor, cursor + protection.ivSize)) : Buffer.from(protection.constantIV);
    cursor += protection.ivSize;
    let pairs = null;
    if (subsampled) {
      const pairCount = readU16(bytes, cursor); cursor += 2;
      pairs = [];
      for (let pair = 0; pair < pairCount; pair++) {
        if (cursor + 6 > box.end) throw failure();
        pairs.push({ clear: readU16(bytes, cursor), encrypted: readU32(bytes, cursor + 2) });
        cursor += 6;
      }
    }
    result.push({ iv, pairs });
  }
  if (cursor !== box.end) throw failure();
  return result;
}

function parseSaiz(bytes, box, sampleCount) {
  if (!box || box.dataStart + 9 > box.end) throw failure();
  const { flags } = fullFlags(bytes, box);
  let cursor = box.dataStart + 4;
  if (flags & 1) cursor += 8;
  if (cursor + 5 > box.end) throw failure();
  const defaultSize = bytes[cursor++];
  if (readU32(bytes, cursor) !== sampleCount) throw failure();
  cursor += 4;
  if (defaultSize) return Array(sampleCount).fill(defaultSize);
  if (cursor + sampleCount !== box.end) throw failure();
  return Array.from(bytes.subarray(cursor, cursor + sampleCount));
}

function parseSaio(bytes, box, base) {
  if (!box || box.dataStart + 12 > box.end) throw failure();
  const { version, flags } = fullFlags(bytes, box);
  let cursor = box.dataStart + 4;
  if (flags & 1) cursor += 8;
  if (readU32(bytes, cursor) !== 1) throw failure('MEDIA_CENC_UNSUPPORTED');
  cursor += 4;
  const offset = version === 0 ? readU32(bytes, cursor) : readU64(bytes, cursor);
  return base + offset;
}

function parseAuxEntries(bytes, start, sizes, protection) {
  if (!Number.isSafeInteger(start) || start < 0 || start > bytes.length) throw failure();
  const result = [];
  let cursor = start;
  for (const size of sizes) {
    const end = cursor + size;
    const ivSize = protection.ivSize;
    if (end > bytes.length || size < ivSize) throw failure();
    const iv = ivSize ? Buffer.from(bytes.subarray(cursor, cursor + ivSize)) : Buffer.from(protection.constantIV);
    cursor += ivSize;
    let pairs = null;
    if (cursor < end) {
      const pairCount = readU16(bytes, cursor); cursor += 2;
      pairs = [];
      for (let pair = 0; pair < pairCount; pair++) {
        if (cursor + 6 > end) throw failure();
        pairs.push({ clear: readU16(bytes, cursor), encrypted: readU32(bytes, cursor + 2) });
        cursor += 6;
      }
    }
    if (cursor !== end) throw failure();
    result.push({ iv, pairs });
  }
  return result;
}

function decryptRanges(bytes, offset, size, encryption, key, iv) {
  if (offset < 0 || size < 0 || offset + size > bytes.length) throw failure();
  const ranges = [];
  if (!encryption.pairs) ranges.push({ offset: 0, size });
  else {
    let cursor = 0;
    for (const pair of encryption.pairs) {
      cursor += pair.clear;
      if (cursor + pair.encrypted > size) throw failure();
      if (pair.encrypted) ranges.push({ offset: cursor, size: pair.encrypted });
      cursor += pair.encrypted;
    }
    if (cursor !== size) throw failure();
  }
  if (!ranges.some(range => range.size > 0)) return;
  iv.fill(0);
  encryption.iv.copy(iv);
  const decipher = createDecipheriv('aes-128-ctr', key, iv);
  const chunkSize = 64 * 1024;
  for (const range of ranges) {
    for (let cursor = 0; cursor < range.size; cursor += chunkSize) {
      const end = Math.min(cursor + chunkSize, range.size);
      const clear = decipher.update(bytes.subarray(offset + range.offset + cursor,
        offset + range.offset + end));
      clear.copy(bytes, offset + range.offset + cursor);
    }
  }
  const final = decipher.final();
  if (final.length) throw failure('MEDIA_CENC_INVALID');
}

function parseTrackBoxes(bytes, trak) {
  const trakChildren = boxes(bytes, trak.dataStart, trak.end);
  const mdia = one(trakChildren, 'mdia');
  const mdiaChildren = mdia && boxes(bytes, mdia.dataStart, mdia.end);
  const minf = mdiaChildren && one(mdiaChildren, 'minf');
  const minfChildren = minf && boxes(bytes, minf.dataStart, minf.end);
  const stbl = minfChildren && one(minfChildren, 'stbl');
  if (!stbl) throw failure();
  return boxes(bytes, stbl.dataStart, stbl.end);
}

function parseProgressiveTrack(bytes, trak) {
  const trakChildren = boxes(bytes, trak.dataStart, trak.end);
  const mdia = one(trakChildren, 'mdia');
  if (!mdia) return null;
  const mdiaChildren = boxes(bytes, mdia.dataStart, mdia.end), minf = one(mdiaChildren, 'minf');
  if (!minf) return null;
  const minfChildren = boxes(bytes, minf.dataStart, minf.end), stbl = one(minfChildren, 'stbl');
  if (!stbl) return null;
  const rows = boxes(bytes, stbl.dataStart, stbl.end);
  const protection = parseSampleEntry(bytes, one(rows, 'stsd'));
  if (!protection) return null;
  const sizes = parseStsz(bytes, one(rows, 'stsz'));
  const chunkBox = one(rows, 'stco') ?? one(rows, 'co64');
  const offsets = sampleOffsets(sizes, parseChunkOffsets(bytes, chunkBox), parseStsc(bytes, one(rows, 'stsc')), bytes.length);
  const senc = one(rows, 'senc'), saiz = one(rows, 'saiz'), saio = one(rows, 'saio');
  const encryption = senc ? parseSenc(bytes, senc, sizes.length, protection)
    : parseAuxEntries(bytes, parseSaio(bytes, saio, 0), parseSaiz(bytes, saiz, sizes.length), protection);
  return { ...protection, sizes, offsets, encryption, auxBoxes: rows.filter(row =>
    row.type === 'senc' || row.type === 'saiz' || row.type === 'saio' ||
    ['sgpd', 'sbgp'].includes(row.type) && row.dataStart + 8 <= row.end && typeAt(bytes, row.dataStart + 4) === 'seig') };
}

function topLevel(bytes) { return boxes(bytes); }

function mutableBytes(value) {
  const source = Buffer.isBuffer(value) ? value : Buffer.from(value);
  return Buffer.from(source);
}

function abortIfNeeded(signal) {
  if (signal?.aborted) throw signal.reason ?? Object.assign(new Error('The operation was aborted'), { name: 'AbortError' });
}

function free(bytes, box) { setType(bytes, box.start + 4, 'free'); }

function decryptSamples(bytes, offsets, sizes, entries, key, signal) {
  const iv = Buffer.alloc(16);
  for (let index = 0; index < sizes.length; index++) {
    abortIfNeeded(signal);
    decryptRanges(bytes, offsets[index], sizes[index], entries[index], key, iv);
  }
}

export async function decryptProgressiveCencMp4(input, clearKeys, { signal, inPlace = false } = {}) {
  abortIfNeeded(signal);
  const bytes = inPlace && Buffer.isBuffer(input) ? input : mutableBytes(input), top = topLevel(bytes);
  if (!one(top, 'ftyp') || !one(top, 'moov') || !one(top, 'mdat') || one(top, 'moof')) throw failure('MEDIA_CENC_UNSUPPORTED');
  const moov = one(top, 'moov'), moovChildren = boxes(bytes, moov.dataStart, moov.end);
  const tracks = many(moovChildren, 'trak').map(trak => parseProgressiveTrack(bytes, trak)).filter(Boolean);
  if (!tracks.length) throw failure('MEDIA_CENC_TRACK_UNAVAILABLE');
  for (const track of tracks) {
    const key = clearKeys.get(track.kid);
    if (!key) throw failure('MEDIA_CENC_KEY_UNAVAILABLE');
    decryptSamples(bytes, track.offsets, track.sizes, track.encryption, key, signal);
    setType(bytes, track.entry.start + 4, track.clearType);
    free(bytes, track.sinf);
    for (const box of track.auxBoxes) free(bytes, box);
  }
  for (const pssh of many(moovChildren, 'pssh')) free(bytes, pssh);
  return bytes;
}

function trackConfigurations(bytes) {
  const top = boxes(bytes), moov = one(top, 'moov');
  if (!moov) throw failure('MEDIA_CENC_INIT_INVALID');
  const moovChildren = boxes(bytes, moov.dataStart, moov.end), configs = new Map();
  for (const trak of many(moovChildren, 'trak')) {
    const trakChildren = boxes(bytes, trak.dataStart, trak.end);
    const mdia = one(trakChildren, 'mdia'), minf = mdia && one(boxes(bytes, mdia.dataStart, mdia.end), 'minf');
    const stbl = minf && one(boxes(bytes, minf.dataStart, minf.end), 'stbl');
    if (!stbl) continue;
    const stblChildren = boxes(bytes, stbl.dataStart, stbl.end);
    const protection = parseSampleEntry(bytes, one(stblChildren, 'stsd'));
    if (!protection) continue;
    const trackId = parseTrackId(bytes, trak);
    configs.set(trackId, { ...protection, trackId });
  }
  return configs;
}

export function transformCencInitSegment(input, { inPlace = false } = {}) {
  const bytes = inPlace && Buffer.isBuffer(input) ? input : mutableBytes(input), tracks = trackConfigurations(bytes), top = boxes(bytes), moov = one(top, 'moov');
  const moovChildren = boxes(bytes, moov.dataStart, moov.end);
  for (const trak of many(moovChildren, 'trak')) {
    const id = parseTrackId(bytes, trak), track = tracks.get(id);
    if (!track) continue;
    setType(bytes, track.entry.start + 4, track.clearType);
    free(bytes, track.sinf);
  }
  for (const pssh of many(moovChildren, 'pssh')) free(bytes, pssh);
  return { bytes, tracks: new Map([...tracks].map(([id, value]) => [id, {
    kid: value.kid, ivSize: value.ivSize, cryptByteBlock: value.cryptByteBlock,
    skipByteBlock: value.skipByteBlock, constantIV: value.constantIV,
  }])) };
}

function parseTfhd(bytes, box, moof) {
  const { flags } = fullFlags(bytes, box);
  let cursor = box.dataStart + 4;
  const trackId = readU32(bytes, cursor); cursor += 4;
  let baseDataOffset = moof.start;
  if (flags & 0x000001) { baseDataOffset = readU64(bytes, cursor); cursor += 8; }
  if (flags & 0x000002) cursor += 4;
  let defaultDuration, defaultSize;
  if (flags & 0x000008) { defaultDuration = readU32(bytes, cursor); cursor += 4; }
  if (flags & 0x000010) { defaultSize = readU32(bytes, cursor); cursor += 4; }
  if (flags & 0x000020) cursor += 4;
  if (cursor !== box.end) throw failure();
  return { trackId, baseDataOffset, baseDataOffsetPresent: (flags & 0x000001) !== 0,
    defaultDuration, defaultSize, defaultBaseIsMoof: (flags & 0x020000) !== 0 };
}

function parseTrun(bytes, box, tfhd, trexSize, priorDataEnd) {
  const { version, flags } = fullFlags(bytes, box);
  if (![0, 1].includes(version)) throw failure();
  let cursor = box.dataStart + 4;
  const count = readU32(bytes, cursor); cursor += 4;
  if (count > 10_000_000) throw failure('MEDIA_CENC_LIMIT');
  let dataOffset = priorDataEnd;
  if (flags & 0x000001) { dataOffset = tfhd.baseDataOffset + readI32(bytes, cursor); cursor += 4; }
  if (flags & 0x000004) cursor += 4;
  const sizes = [];
  for (let index = 0; index < count; index++) {
    if (flags & 0x000100) cursor += 4;
    let size = tfhd.defaultSize ?? trexSize;
    if (flags & 0x000200) { size = readU32(bytes, cursor); cursor += 4; }
    if (flags & 0x000400) cursor += 4;
    if (flags & 0x000800) cursor += 4;
    if (size === undefined) throw failure('MEDIA_CENC_UNSUPPORTED');
    sizes.push(size);
  }
  if (cursor !== box.end) throw failure();
  return { sizes, dataOffset, end: dataOffset + sizes.reduce((sum, size) => sum + size, 0) };
}

function parseTrexBoxSizes(bytes, init) {
  const top = boxes(init), moov = one(top, 'moov'), result = new Map();
  if (!moov) return result;
  for (const mvex of many(boxes(bytes, moov.dataStart, moov.end), 'mvex')) {
    for (const trex of many(boxes(bytes, mvex.dataStart, mvex.end), 'trex')) {
      if (trex.dataStart + 24 > trex.end) throw failure();
      result.set(readU32(bytes, trex.dataStart + 4), readU32(bytes, trex.dataStart + 16));
    }
  }
  return result;
}

function fragmentEntries(bytes, traf, track, count, baseDataOffset, resourceOffset) {
  const rows = boxes(bytes, traf.dataStart, traf.end), senc = one(rows, 'senc');
  if (senc) return parseSenc(bytes, senc, count, track);
  const saiz = one(rows, 'saiz'), saio = one(rows, 'saio');
  if (!saiz || !saio) throw failure('MEDIA_CENC_AUXILIARY_UNAVAILABLE');
  const auxiliaryOffset = parseSaio(bytes, saio, baseDataOffset) - resourceOffset;
  return parseAuxEntries(bytes, auxiliaryOffset, parseSaiz(bytes, saiz, count), track);
}

function protectionAuxBox(bytes, box) {
  if (['senc', 'saiz', 'saio'].includes(box.type)) return true;
  return ['sgpd', 'sbgp'].includes(box.type) && box.dataStart + 8 <= box.end &&
    typeAt(bytes, box.dataStart + 4) === 'seig';
}

export function decryptCencMediaSegment(input, tracks, clearKeys, {
  signal, trexSizes = new Map(), resourceOffset = 0, inPlace = false,
} = {}) {
  abortIfNeeded(signal);
  if (!Number.isSafeInteger(resourceOffset) || resourceOffset < 0) throw failure('MEDIA_CENC_INVALID');
  const bytes = inPlace && Buffer.isBuffer(input) ? input : mutableBytes(input), top = boxes(bytes), moofs = many(top, 'moof');
  if (!moofs.length) return bytes;
  for (const moof of moofs) {
    const moofChildren = boxes(bytes, moof.dataStart, moof.end);
    let implicitOffset = moof.start + resourceOffset;
    for (const traf of many(moofChildren, 'traf')) {
      const trafRows = boxes(bytes, traf.dataStart, traf.end), tfhdBox = one(trafRows, 'tfhd');
      if (!tfhdBox) throw failure();
      const tfhd = parseTfhd(bytes, tfhdBox, moof);
      if (!tfhd.baseDataOffsetPresent)
        tfhd.baseDataOffset = tfhd.defaultBaseIsMoof ? moof.start + resourceOffset : implicitOffset;
      let priorRunEnd = tfhd.baseDataOffset;
      const runs = [];
      for (const trun of many(trafRows, 'trun')) {
        const run = parseTrun(bytes, trun, tfhd, trexSizes.get(tfhd.trackId), priorRunEnd);
        runs.push(run);
        if (run.sizes.length > 0) {
          priorRunEnd = run.end;
          implicitOffset = run.end;
        }
      }
      const track = tracks.get(tfhd.trackId);
      if (!track) continue;
      const sizes = runs.flatMap(run => run.sizes);
      if (!sizes.length) {
        for (const box of trafRows.filter(row => protectionAuxBox(bytes, row))) free(bytes, box);
        continue;
      }
      const offsets = runs.flatMap(run => {
        let cursor = run.dataOffset - resourceOffset;
        return run.sizes.map(size => { const result = cursor; cursor += size; return result; });
      });
      const entries = fragmentEntries(bytes, traf, track, sizes.length,
        tfhd.baseDataOffset, resourceOffset);
      const key = clearKeys.get(track.kid);
      if (!key) throw failure('MEDIA_CENC_KEY_UNAVAILABLE');
      decryptSamples(bytes, offsets, sizes, entries, key, signal);
      for (const box of trafRows.filter(row => protectionAuxBox(bytes, row))) free(bytes, box);
    }
    for (const box of moofChildren.filter(row => row.type === 'pssh')) free(bytes, box);
  }
  return bytes;
}

export function cencTrackConfigurations(input) { return trackConfigurations(mutableBytes(input)); }
export function cencTrexSampleSizes(input, { inPlace = false } = {}) {
  const bytes = inPlace && Buffer.isBuffer(input) ? input : mutableBytes(input);
  return parseTrexBoxSizes(bytes, bytes);
}
