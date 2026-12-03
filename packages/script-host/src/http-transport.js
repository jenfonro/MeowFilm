import { createBrotliDecompress, createGunzip, createInflate } from 'node:zlib';
import { requireValue } from './errors.js';

export const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
export const CONTENT_ENCODING_METHODS = Object.freeze({
  __proto__: null,
  gzip: 'createGunzip',
  'x-gzip': 'createGunzip',
  deflate: 'createInflate',
  br: 'createBrotliDecompress',
});
const decompressors = {
  __proto__: null,
  gzip: createGunzip,
  'x-gzip': createGunzip,
  deflate: createInflate,
  br: createBrotliDecompress,
};

export function createDecompressor(encoding) {
  return Object.hasOwn(decompressors, encoding) ? decompressors[encoding]() : null;
}

export function redirectShouldResetToGet(statusCode, method) {
  return (statusCode === 303 && method !== 'HEAD') ||
    ([301, 302].includes(statusCode) && method === 'POST');
}

export function parseContentEncodings(headerValue, method, statusCode, { strict = true } = {}) {
  if (method === 'HEAD' || [204, 205, 304].includes(statusCode)) return [];
  const raw = Array.isArray(headerValue) ? headerValue.join(',') : String(headerValue ?? '');
  const tokens = raw.split(',').map(value => value.trim().toLowerCase()).filter(Boolean).reverse();
  const list = [];
  for (const encoding of tokens) {
    if (encoding === 'identity') continue;
    if (!Object.hasOwn(decompressors, encoding)) {
      if (strict) requireValue(false, 'UNSUPPORTED_OPTION');
      return [];
    }
    list.push(encoding);
  }
  return list;
}
