import { createTransport } from '@meowfilm/runtime-bridge/transport';
import { requireValue } from './errors.js';

/** Complete source downloads, not the guest HTTP adapter or a media proxy. */
export function createSourceDownload({
  maxRedirects = 5,
  debug,
  debugCategory = 'runtime-node',
  debugSub = 'source.download',
} = {}) {
  requireValue(Number.isSafeInteger(maxRedirects) && maxRedirects >= 0 && maxRedirects <= 10);
  const transport = createTransport({ error: code => Object.assign(new Error(code), { code }), timeoutMs: 30_000, debug, debugCat: debugCategory, debugSub });
  const download = async ({ url: input, options = {}, signal, scope, validateURL }) => {
    requireValue(signal instanceof AbortSignal && typeof validateURL === 'function' &&
      options && typeof options === 'object' && !Array.isArray(options) &&
      (options.followRedirect === undefined || typeof options.followRedirect === 'boolean'));
    const follow = options.followRedirect === false ? 0 : maxRedirects;
    const result = await transport.request({ url: input, method: 'GET', signal, validateURL, follow, debugMeta: scope });
    return { statusCode: result.status, statusMessage: result.statusMessage, headers: result.headers, body: result.body, url: result.url };
  };
  download.close = () => transport.close();
  return download;
}
