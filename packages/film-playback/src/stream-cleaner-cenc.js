export function importCencBoxes(bytes, failure) {
  const result = [];
  for (let offset = 0; offset < bytes.length;) {
    if (offset + 8 > bytes.length) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
    const short = bytes.readUInt32BE(offset), header = short === 1 ? 16 : 8;
    if (short === 1 && offset + 16 > bytes.length) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
    const wideSize = short === 1 ? bytes.readBigUInt64BE(offset + 8) : null;
    if (wideSize !== null && wideSize > BigInt(Number.MAX_SAFE_INTEGER)) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
    const size = short === 1 ? Number(wideSize) : short === 0 ? bytes.length - offset : short;
    if (size < header || offset + size > bytes.length) throw failure('MEDIA_CENC_SEGMENT_MALFORMED');
    result.push({ type: bytes.toString('latin1', offset + 4, offset + 8) });
    offset += size;
  }
  return result;
}

export function createCencResourceReader({ failure, upstream, clientForwarded, readBody,
  decryptProgressiveCencMp4, transformCencInitSegment, cencTrexSampleSizes, decryptCencMediaSegment }) {
  const importBoxes = bytes => importCencBoxes(bytes, failure);
  async function readCencResource(work, resource, method, request) {
    const owner = work.owner;
    const headers = {};
    if (resource.route !== 'stream') Object.assign(headers, clientForwarded(request));
    const { incoming, url } = await upstream(work, resource.url, method, headers);
    if (method === 'HEAD') return { incoming, url };
    if (incoming.statusCode < 200 || incoming.statusCode >= 300) return { incoming, url };
    const bytes = await readBody(work, incoming, 128 * 1024 * 1024);
    let resourceOffset = 0;
    if (incoming.statusCode === 206) {
      const range = /^bytes (\d+)-(\d+)\/(\d+|\*)$/.exec(String(incoming.headers['content-range'] ?? ''));
      if (!range || !Number.isSafeInteger(Number(range[1])) || !Number.isSafeInteger(Number(range[2])) ||
          Number(range[2]) - Number(range[1]) + 1 !== bytes.length) throw failure('MEDIA_INVALID_RANGE');
      resourceOffset = Number(range[1]);
    }
    const atomList = importBoxes(bytes);
    const hasMoov = atomList.some(box => box.type === 'moov');
    const hasFtyp = atomList.some(box => box.type === 'ftyp');
    const hasMdat = atomList.some(box => box.type === 'mdat');
    const hasMoof = atomList.some(box => box.type === 'moof');
    if (hasFtyp && hasMoov && hasMdat && !hasMoof) {
      const clear = await decryptProgressiveCencMp4(bytes, owner.clearKeys,
        { signal: owner.controller.signal, inPlace: true });
      return { incoming, bytes: clear, url, type: 'video/mp4' };
    }
    let rendition = owner.tracksByRoute.get(resource.renditionId ?? resource.route);
    if (hasMoov) {
      const transformed = transformCencInitSegment(bytes, { inPlace: true });
      rendition = {
        tracks: transformed.tracks, trexSizes: cencTrexSampleSizes(bytes, { inPlace: true }),
      };
      owner.tracksByRoute.set(resource.renditionId ?? resource.route, rendition);
      if (!hasMoof) return { incoming, bytes: transformed.bytes, url, type: 'video/mp4' };
      return { incoming, bytes: decryptCencMediaSegment(transformed.bytes, rendition.tracks, owner.clearKeys,
        { signal: owner.controller.signal, trexSizes: rendition.trexSizes, resourceOffset, inPlace: true }), url, type: 'video/mp4' };
    }
    if (!hasMoof) {
      if (hasMdat) throw failure('MEDIA_CENC_INIT_UNAVAILABLE');
      return { incoming, bytes, url, type: incoming.headers['content-type'] ?? 'video/mp4' };
    }
    if (!rendition) throw failure('MEDIA_CENC_INIT_UNAVAILABLE');
    return { incoming, bytes: decryptCencMediaSegment(bytes, rendition.tracks, owner.clearKeys,
      { signal: owner.controller.signal, trexSizes: rendition.trexSizes, resourceOffset, inPlace: true }), url, type: 'video/iso.segment' };
  }

  return readCencResource;
}
