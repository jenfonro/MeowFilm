import { Buffer, isUtf8 } from 'node:buffer';
import { BridgeError } from './errors.js';
import { parseJSONText } from './json-value.js';

export function parseJSON(bytes) {
  if (!(bytes instanceof Uint8Array) || !isUtf8(bytes)) throw new BridgeError('INVALID_REQUEST');
  return parseJSONText(Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    .toString('utf8').replace(/^\uFEFF/, ''));
}

export const decodeJSONValue = parseJSON;
