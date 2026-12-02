import { createHash } from 'node:crypto';
import { BridgeError } from './errors.js';

const hosts = { baidu: ['pan.baidu.com'], quark: ['pan.quark.cn', 'drive.quark.cn', 'drive-pc.quark.cn'],
  uc: ['drive.uc.cn', 'pc-api.uc.cn', 'fast.uc.cn', 'open-api-drive.uc.cn'],
  tianyi: ['cloud.189.cn', 'h5.cloud.189.cn', 'content.21cn.com', 'api.cloud.21cn.com'],
  yidong: ['caiyun.139.com', 'yun.139.com', '139.com'] };

export function providerForHost(host) {
  return Object.keys(hosts).find(provider => hosts[provider].some(value =>
    host === value || host.endsWith('.' + value))) ?? null;
}

export function parseShare(value, password = '') {
  let url;
  const annotated = /^(https?:\/\/[^\s（）()]+)\s*[（(]\s*(?:提取码|访问码|密码)\s*[:：]\s*([A-Za-z0-9]{1,16})\s*[）)]$/i.exec(String(value));
  try { url = new URL(annotated ? annotated[1] : value); } catch { return null; }
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) return null;
  const provider = providerForHost(url.hostname);
  const q = url.searchParams;
  let id = provider === 'baidu' ? /^\/s\/([\w-]+)\/?$/.exec(url.pathname)?.[1]?.replace(/^1/, '') || q.get('surl')
    : ['quark', 'uc'].includes(provider) ? /^\/s\/([\w-]+)\/?$/.exec(url.pathname)?.[1]
    : provider === 'tianyi' ? /^\/t\/([\w-]+)\/?$/.exec(url.pathname)?.[1] || q.get('shareCode') || q.get('code')
    : provider === 'yidong' ? q.get('linkID') || q.get('linkId') ||
      (/\/(?:m|w|p)\/i\/([\w-]+)/.exec(url.pathname + url.hash)?.[1]) ||
      (/^\/m\/i\/?$/.test(url.pathname) ? url.search.slice(1).split('&')[0] : '') : null;
  if (!id || !/^[A-Za-z0-9_-]{4,256}$/.test(id) || /^(?:root\d*|share|nopass)$/i.test(id)) return null;
  const hashQuery = new URLSearchParams(url.hash.includes('?') ? url.hash.slice(url.hash.indexOf('?') + 1) : '');
  password ||= q.get('pwd') || q.get('passcode') || q.get('accessCode') || q.get('password') || q.get('passwd') ||
    hashQuery.get('pwd') || hashQuery.get('passwd') || annotated?.[2] || '';
  const bases = { baidu: 'https://pan.baidu.com/s/1', quark: 'https://pan.quark.cn/s/',
    uc: 'https://drive.uc.cn/s/', tianyi: 'https://cloud.189.cn/t/', yidong: 'https://caiyun.139.com/m/i?' };
  return { provider, shareId: id, url: bases[provider] + id, password };
}

export function encodePanResource(share) {
  return 'meow.pan.v1.' + Buffer.from(JSON.stringify(share)).toString('base64url');
}

export function decodePanResource(value) {
  if (typeof value !== 'string' || !value.startsWith('meow.pan.v1.')) return null;
  try {
    const share = JSON.parse(Buffer.from(value.slice(12), 'base64url').toString());
    const verified = parseShare(share.url, share.password);
    if (!(verified && verified.provider === share.provider && verified.shareId === share.shareId &&
        typeof share.installationId === 'string' && typeof share.siteId === 'string')) throw new Error();
    return { ...verified, installationId: share.installationId, siteId: share.siteId };
  } catch { throw new BridgeError('INVALID_REQUEST'); }
}

export const shareIdentity = share => createHash('sha256')
  .update(share.provider + ':' + share.shareId).digest('hex').slice(0, 24);
