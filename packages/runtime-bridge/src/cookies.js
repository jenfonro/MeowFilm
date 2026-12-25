const cookieName = /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/;
const isIP = value => value.includes(':') || /^\[(?:[0-9a-f:.]+)\]$/i.test(value) || /^(?:\d+\.)+\d+$/.test(value);
function asciiDomain(value) {
  try {
    const url = new URL('http://' + value);
    if (url.port || url.pathname !== '/' || url.search || url.hash || url.username || url.password || url.hostname === '') return '';
    return url.hostname.toLowerCase();
  } catch { return ''; }
}
const values = value => typeof value === 'string' ? [value] : Array.isArray(value) ? value : [];
function pair(source) {
  const equals = source.indexOf('=');
  if (equals < 1) return null;
  const name = source.slice(0, equals).trim(), value = source.slice(equals + 1).trim();
  if (!cookieName.test(name) || /[\x00-\x20\x7f;]/.test(value)) return null;
  return { name, value };
}
export function parseCookieHeader(value) {
  return values(value).flatMap(header => typeof header === 'string' ? header.split(';').map(pair).filter(Boolean) : []);
}
export function formatCookieHeader(cookies) { return [...cookies].map(cookie => `${cookie.name}=${cookie.value}`).join('; '); }
export function parseSetCookie(source, now = Date.now()) {
  if (typeof source !== 'string') return null;
  const [first, ...attributes] = source.split(';'), cookie = pair(first);
  if (!cookie) return null;
  let maxAge, expires; cookie.secure = false; cookie.httpOnly = false; cookie.sameSite = null;
  for (const attribute of attributes) {
    const index = attribute.indexOf('='), name = (index < 0 ? attribute : attribute.slice(0, index)).trim().toLowerCase();
    const rawValue = index < 0 ? '' : attribute.slice(index + 1);
    if (/\r|\n|\0/.test(rawValue)) return null;
    const value = rawValue.trim();
    if (name === 'domain') cookie.domain = value;
    else if (name === 'path') cookie.path = value;
    else if (name === 'secure') cookie.secure = true;
    else if (name === 'httponly') cookie.httpOnly = true;
    else if (name === 'samesite') { const normalized = value.toLowerCase(); cookie.sameSite = ['lax', 'strict', 'none'].includes(normalized) ? normalized : null; }
    else if (name === 'max-age' && /^-?\d+$/.test(value)) maxAge = Number(value);
    else if (name === 'expires' && Number.isFinite(Date.parse(value))) expires = Date.parse(value);
  }
  cookie.expires = maxAge === undefined ? expires ?? null : maxAge <= 0 ? 0 : now + Math.min(maxAge, Math.floor((Number.MAX_SAFE_INTEGER - now) / 1000)) * 1000;
  return cookie;
}
export const domainMatches = (host, domain) => host === domain || (!isIP(host) && host.endsWith(`.${domain}`));
export function defaultCookiePath(path) { const slash = path.lastIndexOf('/'); return slash <= 0 ? '/' : path.slice(0, slash); }
export function pathMatches(path, cookiePath) { return path === cookiePath || path.startsWith(cookiePath) && (cookiePath.endsWith('/') || path[cookiePath.length] === '/'); }
function address(value) {
  const url = new URL(value);
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) throw new TypeError('Invalid cookie URL');
  return url;
}
export function mergeCookie(cookieHeader, setCookieHeaders, { now = Date.now(), filter = () => true } = {}) {
  const map = new Map(parseCookieHeader(cookieHeader).map(cookie => [cookie.name, cookie]));
  for (const raw of values(setCookieHeaders)) {
    const cookie = parseSetCookie(raw, now);
    if (!cookie || !filter(cookie)) continue;
    if (cookie.expires !== null && cookie.expires <= now) map.delete(cookie.name); else map.set(cookie.name, cookie);
  }
  return formatCookieHeader(map.values());
}
export class CookieJar {
  #cookies = new Map(); #sequence = 0;
  constructor({ allowDomain = (domain, host) => {
    const ascii = asciiDomain(domain);
    return Boolean(ascii && !ascii.endsWith('.') && !isIP(ascii) && ascii.includes('.') && domainMatches(host, ascii));
  } } = {}) { this.allowDomain = allowDomain; }
  set(value, headers, { now = Date.now() } = {}) {
    const url = address(value), host = url.hostname.toLowerCase();
    for (const raw of values(headers)) {
      const cookie = parseSetCookie(raw, now); if (!cookie) continue;
      cookie.hostOnly = cookie.domain === undefined;
      if (cookie.hostOnly) cookie.domain = host;
      else { const domain = asciiDomain(cookie.domain.replace(/^\./, '')); if (!domain || domain.endsWith('.') || isIP(domain) || !this.allowDomain(domain, host) || !domainMatches(host, domain)) continue; cookie.domain = domain; }
      if (cookie.name.startsWith('__Secure-') && (!cookie.secure || url.protocol !== 'https:')) continue;
      if (cookie.name.startsWith('__Host-') && (!cookie.hostOnly || cookie.secure !== true || url.protocol !== 'https:' || cookie.path !== '/')) continue;
      cookie.path = cookie.path?.startsWith('/') ? cookie.path : defaultCookiePath(url.pathname);
      const key = `${cookie.domain}\0${cookie.path}\0${cookie.name}`;
      if (cookie.expires !== null && cookie.expires <= now) this.#cookies.delete(key);
      else { cookie.sequence = this.#cookies.get(key)?.sequence ?? this.#sequence++; this.#cookies.set(key, cookie); }
    }
  }
  seed(value, header) {
    const url = address(value), host = url.hostname.toLowerCase(), path = defaultCookiePath(url.pathname);
    for (const cookie of parseCookieHeader(header)) {
      const key = `${host}\0${path}\0${cookie.name}`;
      this.#cookies.set(key, { ...cookie, domain: host, path, hostOnly: true, secure: Boolean(cookie.secure), httpOnly: Boolean(cookie.httpOnly), sameSite: cookie.sameSite ?? null, expires: null, sequence: this.#cookies.get(key)?.sequence ?? this.#sequence++ });
    }
  }
  header(value, { now = Date.now() } = {}) {
    const url = address(value), host = url.hostname.toLowerCase(), found = [];
    for (const [key, cookie] of this.#cookies) {
      if (cookie.expires !== null && cookie.expires <= now) { this.#cookies.delete(key); continue; }
      if ((cookie.hostOnly ? host !== cookie.domain : !domainMatches(host, cookie.domain)) || cookie.secure && url.protocol !== 'https:' || !pathMatches(url.pathname, cookie.path)) continue;
      found.push(cookie);
    }
    found.sort((a, b) => b.path.length - a.path.length || a.sequence - b.sequence);
    return formatCookieHeader(found);
  }
  entries() { return [...this.#cookies.values()].map(cookie => ({ ...cookie })); }
  restore(entries) { for (const cookie of entries) { const key = `${cookie.domain}\0${cookie.path}\0${cookie.name}`; this.#cookies.set(key, { ...cookie }); this.#sequence = Math.max(this.#sequence, cookie.sequence + 1); } }
  clear(value) { if (value === undefined) { this.#cookies.clear(); this.#sequence = 0; return; } const url = address(value), host = url.hostname.toLowerCase(); for (const [key, cookie] of this.#cookies) if ((cookie.hostOnly ? cookie.domain === host : domainMatches(host, cookie.domain)) && pathMatches(url.pathname || '/', cookie.path)) this.#cookies.delete(key); }
}
