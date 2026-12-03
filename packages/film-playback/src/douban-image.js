const imageRoute = '/v1/douban/images/';
const imageHost = /^img[a-z0-9-]*\.(?:(?:doubanio|douban)\.com|doubanio\.(?:cmliussss\.(?:net|com)|ee))$/;
const control = /[\u0000-\u0020\u007f\\]/;
const failure = () => Object.assign(new Error('UPSTREAM_FORMAT'), { code: 'UPSTREAM_FORMAT' });
const parseURL = value => { try { return new URL(value); } catch { return null; } };

function relativeImage(path) {
  const source = path.startsWith(imageRoute) ? path.slice(imageRoute.length) : path.slice(1);
  if (!source.split('/').every(part => /^[A-Za-z0-9._~-]+$/.test(part) && part !== '.' && part !== '..')) {
    throw failure();
  }
  return imageRoute + source;
}

function sourceURL(value) {
  const address = value.startsWith('//') ? 'https:' + value : value;
  const url = !control.test(address) && /^https?:\/\//i.test(address) ? parseURL(address) : null;
  if (!url) throw failure();
  return url;
}

/** Stable provider paths are independent of the current image relay. */
export function normalizeDoubanImageURL(value, { origin, prefix = '', proxy } = {}) {
  if (value === '') return value;
  if (typeof value !== 'string') return value;
  let raw = value;
  if (proxy && raw.startsWith(proxy.before) && raw.endsWith(proxy.after)) {
    const inner = raw.slice(proxy.before.length, proxy.after ? -proxy.after.length : undefined);
    try { raw = proxy.encoded ? decodeURIComponent(inner) : inner; }
    catch { throw failure(); }
  }
  if (raw.startsWith('/') && !raw.startsWith('//')) return raw.startsWith(imageRoute) ? relativeImage(raw) : raw;

  const url = sourceURL(raw);
  const configuredBase = origin ? new URL(origin).origin : undefined;
  const configured = url.origin === configuredBase && (prefix === '' || url.pathname.startsWith(prefix + '/'));
  if ((configured || imageHost.test(url.hostname))) {
    return relativeImage(configured ? url.pathname.slice(prefix.length) : url.pathname);
  }

  // Previously wrapped references may come from a different relay. Only an
  // embedded known source image can give an otherwise unknown relay identity.
  const nested = url.pathname.match(/https?(?::\/\/|%3a%2f%2f).*/i)?.[0];
  const wrapped = [...url.searchParams.values()];
  if (nested) {
    try { wrapped.push(decodeURIComponent(nested)); } catch (error) { if (!(error instanceof URIError)) throw error; }
  }
  for (const address of wrapped) {
    const source = !control.test(address) && /^https?:\/\//i.test(address) ? parseURL(address) : null;
    if (!source || !imageHost.test(source.hostname)) continue;
    return relativeImage(source.pathname);
  }
  if (imageHost.test(url.hostname)) return relativeImage(url.pathname);
  return url.href;
}
