import { storageError } from './errors.js';
import { createStorageHost } from './host.js';

export { storageError, createStorageHost };

// ---- 批 3A/3B 最后一个消费方迁到注入的 `storageHost.openDatabase` 后，本段整体物理删除（R4-02） ----
let installed = null;

export function installStorageHost(host) {
  if (installed) throw storageError('STORAGE_CONFIGURATION');
  installed = host;
}
export function openDatabase(dataRoot, options) {
  if (!installed) throw storageError('STORAGE_DRIVER_REQUIRED');
  return installed.openDatabase(dataRoot, options);
}
