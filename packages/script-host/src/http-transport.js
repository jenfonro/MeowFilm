import {
  MAX_DECOMPRESSED_BYTES,
  MAX_REQUEST_BODY_BYTES,
  MAX_MANIFEST_BYTES,
  MAX_CONTENT_ENCODINGS,
  REDIRECT_STATUSES,
  HOP_ONLY_HEADERS,
  CONTENT_ENCODING_METHODS,
  createDecompressor,
  redirectShouldResetToGet,
  stripRedirectHeaders,
  parseContentEncodings as parseBridgeContentEncodings,
} from '@meowfilm/runtime-bridge/transport';
import { requireValue } from './errors.js';

export {
  MAX_DECOMPRESSED_BYTES,
  MAX_REQUEST_BODY_BYTES,
  MAX_MANIFEST_BYTES,
  MAX_CONTENT_ENCODINGS,
  REDIRECT_STATUSES,
  HOP_ONLY_HEADERS,
  CONTENT_ENCODING_METHODS,
  createDecompressor,
  redirectShouldResetToGet,
  stripRedirectHeaders,
};

export function parseContentEncodings(headerValue, method, statusCode, { strict = true, maxEncodings = MAX_CONTENT_ENCODINGS } = {}) {
  return parseBridgeContentEncodings(headerValue, method, statusCode, {
    strict,
    maxEncodings,
    onUnsupported: () => requireValue(false, 'UNSUPPORTED_OPTION'),
    onLimit: () => requireValue(false, 'RESOURCE_LIMIT'),
  });
}
