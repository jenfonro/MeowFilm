import { fail } from './errors.js';
import { createHttpProvider } from './providers/http-provider.js';
import { createOpenListProvider } from './providers/openlist-provider.js';
import { createWebDAVProvider } from './providers/webdav-provider.js';

export function createSyncProvider(kind, storeBridge) {
  switch (kind) {
    case 'http':
      return createHttpProvider(storeBridge);
    case 'openlist':
      return createOpenListProvider(storeBridge);
    case 'webdav':
      return createWebDAVProvider(storeBridge);
    default:
      fail('INVALID_REQUEST', { details: { field: 'providerKind' } });
  }
}
