import { brotliDecompress, gunzip, inflate } from 'node:zlib';
import { promisify } from 'node:util';
import { decodeManifest, elements, localName, parseXML, rewriteDASH, rewriteHLS, serializeXMLChunks } from '@meowfilm/runtime-bridge/media-manifest';

const decompress = {
  br: promisify(brotliDecompress),
  deflate: promisify(inflate),
  gzip: promisify(gunzip),
};

export async function readManifestText(record, incoming, readBody) {
  let bytes = await readBody(record, incoming, 8 * 1024 * 1024);
  const encoding = String(incoming.headers['content-encoding'] ?? '').trim().toLowerCase();
  if (encoding && encoding !== 'identity') {
    if (!Object.hasOwn(decompress, encoding)) throw Object.assign(new Error('MEDIA_MANIFEST_UNSUPPORTED'), { code: 'MEDIA_MANIFEST_UNSUPPORTED' });
    try { bytes = await decompress[encoding](bytes, { maxOutputLength: 8 * 1024 * 1024 }); }
    catch (error) {
      if (error?.code === 'ERR_BUFFER_TOO_LARGE') throw Object.assign(new Error('MEDIA_MANIFEST_INVALID'), { code: 'MEDIA_MANIFEST_INVALID' });
      throw error;
    }
  }
  try { return decodeManifest(bytes); }
  catch { throw Object.assign(new Error('MEDIA_MANIFEST_INVALID'), { code: 'MEDIA_MANIFEST_INVALID' }); }
}

export function removeDashContentProtection(document) {
  const visit = node => {
    if (!Array.isArray(node.children)) return;
    node.children = node.children.filter(child => !child.name || localName(child) !== 'ContentProtection');
    for (const child of elements(node)) visit(child);
  };
  visit(document);
  return [...serializeXMLChunks(document)].join('');
}

export function rewriteManifestDocument(manifest, url, format, resource, { owner, clearKeys, hlsUrl, dashUrl }) {
  if (format === 'hls') return rewriteHLS(manifest, url, spec => hlsUrl(owner, spec), resource.hlsVariables);
  if (clearKeys) return rewriteDASH(removeDashContentProtection(parseXML(manifest)), url, spec => dashUrl(owner, spec));
  return rewriteDASH(manifest, url, spec => dashUrl(owner, spec));
}
