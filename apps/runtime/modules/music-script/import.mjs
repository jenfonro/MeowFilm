import { randomUUID } from 'node:crypto';
import { createSourceDownload, ScriptHostError } from '@meowfilm/script-host';
import { Failure, installation, integer, requireValue } from './invoke.mjs';

const downloadTimeout = 30000;

export function sourceURL(value) {
  requireValue(typeof value === 'string', 'INVALID_SOURCE_URL');
  const input = value.trim();
  requireValue(input.length > 0 && !/[\u0000-\u0020\u007f]/.test(input), 'INVALID_SOURCE_URL');
  let url;
  try { url = new URL(input); } catch { throw new Failure('INVALID_SOURCE_URL'); }
  requireValue(['http:', 'https:'].includes(url.protocol) && url.hostname.length > 0 && !url.username && !url.password,
    'INVALID_SOURCE_URL');
  url.hash = '';
  return url.href;
}

export function sourceBasename(url) {
  try {
    const name = decodeURIComponent(new URL(url).pathname.split('/').pop());
    return name.length > 0 && name.length <= 255 && !/[\\/:*?"<>|\u0000-\u001f]/.test(name) ? name : 'source.js';
  } catch { return 'source.js'; }
}

export function createMusicImporter({
  debug,
  track,
  guard,
  catalogApi,
  invoker,
  sources,
  locked,
  interrupt,
}) {
  const download = createSourceDownload({ debug, debugCategory: 'music-playback', debugSub: 'music.script.download' });

  async function fetchSource(url, signal, id) {
    const timeout = new AbortController();
    const timer = setTimeout(() => timeout.abort(), downloadTimeout);
    try { timer?.unref?.(); } catch { /* The active timer still bounds the download. */ }
    let response;
    try {
      response = await track({ installationId: id }, Promise.resolve().then(() => download({
        url, options: { followRedirect: true },
        signal: AbortSignal.any([signal, timeout.signal]), validateURL: sourceURL,
      })), 'download');
      guard(signal);
      requireValue(!timeout.signal.aborted, 'TIMEOUT');
    } catch (error) {
      if (signal.aborted) throw new Failure('CANCELLED');
      if (timeout.signal.aborted) throw new Failure('TIMEOUT');
      if (error instanceof ScriptHostError && error.code === 'RESOURCE_LIMIT') throw new Failure('LIMIT');
      throw new Failure('SOURCE_DOWNLOAD_FAILED');
    } finally { clearTimeout(timer); }
    requireValue(response?.statusCode === 200 && Buffer.isBuffer(response.body) && response.body.length > 0,
      'SOURCE_DOWNLOAD_FAILED');
    return response.body;
  }

  function addFromUpload(params, signal) {
    installation(params.installationId);
    integer(params.sourceRevision, 1);
    return locked(params.installationId, signal, async scoped => {
      guard(scoped);
      requireValue(!catalogApi.catalog().installations.some(item => item?.id === params.installationId), 'STALE_SOURCE');
      const input = sources.take(params.installationId, params.sourceRevision);
      const bytes = Buffer.from(input.source);
      let prepared, published = false;
      try {
        prepared = catalogApi.prepare(bytes, input.basename, input.contentHash);
        const result = await catalogApi.add(params.installationId, prepared, { kind: 'file' });
        published = true;
        return result;
      } finally {
        sources.finish(input, published);
        if (prepared) catalogApi.releaseSource(prepared.version);
      }
    });
  }

  async function downloadSource(params, signal) {
    requireValue(params.enabled === undefined || typeof params.enabled === 'boolean', 'INVALID_REQUEST');
    requireValue(params.suppressOutbox === undefined || typeof params.suppressOutbox === 'boolean', 'INVALID_REQUEST');
    const suppressOutbox = params.suppressOutbox === true;
    const url = sourceURL(params.url);
    if (params.installationId === undefined || params.installationId === null) {
      const id = randomUUID();
      const bytes = await fetchSource(url, signal, id);
      let prepared;
      try {
        guard(signal);
        prepared = catalogApi.prepare(bytes, sourceBasename(url));
        return await catalogApi.add(id, prepared, { kind: 'network', url }, { suppressOutbox });
      } finally { if (prepared) catalogApi.releaseSource(prepared.version); }
    }
    installation(params.installationId);
    const id = params.installationId;
    const existing = catalogApi.catalog().installations.find(entry => entry?.id === id);
    if (existing) {
      requireValue(existing.origin.kind === 'network', 'INVALID_REQUEST');
      interrupt(id);
      return locked(id, signal, async scoped => {
        const currentItem = catalogApi.find(id);
        requireValue(currentItem.origin.kind === 'network', 'INVALID_REQUEST');
        const bytes = await fetchSource(url, scoped, id);
        let prepared;
        try {
          guard(scoped);
          prepared = catalogApi.prepare(bytes, sourceBasename(url));
          return await invoker.replace(id, prepared.version, currentItem.current, scoped, {
            origin: { kind: 'network', url },
            enabled: params.enabled,
            suppressOutbox,
          });
        } finally { if (prepared) catalogApi.releaseSource(prepared.version); }
      });
    }
    return locked(id, signal, async scoped => {
      guard(scoped);
      const bytes = await fetchSource(url, scoped, id);
      let prepared;
      try {
        guard(scoped);
        prepared = catalogApi.prepare(bytes, sourceBasename(url));
        return await catalogApi.add(id, prepared, { kind: 'network', url }, { suppressOutbox });
      } finally { if (prepared) catalogApi.releaseSource(prepared.version); }
    });
  }

  function updateSource(params, signal) {
    installation(params.installationId);
    requireValue(params.suppressOutbox === undefined || typeof params.suppressOutbox === 'boolean', 'INVALID_REQUEST');
    const suppressOutbox = params.suppressOutbox === true;
    const admitted = catalogApi.find(params.installationId);
    if (admitted.origin.kind === 'file') {
      integer(params.sourceRevision, 1);
      sources.peek(params.installationId, params.sourceRevision);
    }
    interrupt(params.installationId);
    return locked(params.installationId, signal, async scoped => {
      const item = catalogApi.find(params.installationId);
      let input, prepared, published = false;
      try {
        let bytes;
        if (item.origin.kind === 'network') bytes = await fetchSource(item.origin.url, scoped, item.id);
        else {
          input = sources.take(item.id, params.sourceRevision);
          bytes = Buffer.from(input.source);
        }
        guard(scoped);
        prepared = catalogApi.prepare(bytes, input?.basename ?? sourceBasename(item.origin.url), input?.contentHash);
        const result = await invoker.replace(item.id, prepared.version, item.current, scoped, { suppressOutbox });
        published = true;
        return result;
      } finally {
        if (input) sources.finish(input, published);
        if (prepared) catalogApi.releaseSource(prepared.version);
      }
    });
  }

  return {
    addFromUpload,
    downloadSource,
    updateSource,
    close: () => download.close?.(),
  };
}
