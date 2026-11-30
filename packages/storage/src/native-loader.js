import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { constants } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { storageError } from './engine/errors.js';

const require = createRequire(import.meta.url);
const artifactFile = new URL('../build/Release/storage_native.node', import.meta.url);
const receiptFile = new URL('../build/Release/storage-native.json', import.meta.url);

let binding;
let cachedReceipt;

function readReceipt() {
  if (cachedReceipt) return cachedReceipt;
  let receipt;
  try { receipt = JSON.parse(readFileSync(receiptFile, 'utf8')); }
  catch { throw storageError('NATIVE_ARTIFACT_INVALID'); }
  if (!receipt || typeof receipt !== 'object' || receipt.schemaVersion !== 1 ||
      receipt.abi !== 1 || receipt.napi !== 8) {
    throw storageError('NATIVE_ARTIFACT_INVALID');
  }
  cachedReceipt = receipt;
  return receipt;
}

function isValidIOSTarget(receipt) {
  const target = receipt.target;
  return receipt.platform === 'ios' && receipt.arch === process.arch
    && ['iphoneos', 'iphonesimulator'].includes(target?.sdk)
    && target.platform === 'ios' && target.arch === process.arch
    && target.variant === (target.sdk === 'iphonesimulator' ? 'simulator' : null)
    && ['arm64', 'x86_64'].includes(target.xcframeworkArchitecture)
    && typeof target.minimumOS === 'string'
    && (target.sdk !== 'iphoneos' || target.arch === 'arm64')
    && ['arm64', 'x64'].includes(target.arch);
}

/** Launch checks entry and ABI/build identity only; source/hash inventory is verified at build/package time. */
export function loadBinding() {
  if (binding) return binding;
  const receipt = readReceipt();
  if (Number(process.versions.napi) < 8) throw storageError('NATIVE_ABI_MISMATCH');
  if (process.platform === 'ios') {
    const { target } = receipt;
    if (!isValidIOSTarget(receipt)
        || !/^[a-f0-9]{64}$/.test(receipt.bindingIdentity ?? '')
        || typeof receipt.sqlite?.version !== 'string' || !/^\d+\.\d+\.\d+$/.test(receipt.sqlite.version)) {
      throw storageError('NATIVE_ARTIFACT_INVALID');
    }
    const self = fileURLToPath(import.meta.url);
    const suffix = '/Runtime/node_modules/@meowfilm/storage/src/native-loader.js';
    if (!self.endsWith(suffix)) throw storageError('NATIVE_ARTIFACT_INVALID');
    const executable = join(self.slice(0, -suffix.length),
      'Frameworks/MeowStorageNative.framework/MeowStorageNative');
    const module = { exports: {} };
    try { process.dlopen(module, executable, constants.dlopen.RTLD_NOW | constants.dlopen.RTLD_LOCAL); }
    catch { throw storageError('NATIVE_ARTIFACT_INVALID'); }
    const loaded = module.exports;
    if (loaded.abi !== 1 || loaded.napi !== 8 || loaded.bindingIdentity !== receipt.bindingIdentity
        || loaded.sdk !== target.sdk || loaded.arch !== target.arch || loaded.minimumOS !== target.minimumOS
        || loaded.storageSQLiteVersion !== receipt.sqlite.version) {
      throw storageError('NATIVE_ABI_MISMATCH');
    }
    return binding = loaded;
  }
  if (receipt.platform !== process.platform || receipt.arch !== process.arch ||
      receipt.toolchain?.node !== process.versions.node) {
    throw storageError('NATIVE_ARTIFACT_INVALID');
  }
  let loaded;
  try { loaded = require(fileURLToPath(artifactFile)); }
  catch { throw storageError('NATIVE_ARTIFACT_INVALID'); }
  if (loaded.abi !== 1 || loaded.napi !== 8) throw storageError('NATIVE_ABI_MISMATCH');
  return binding = loaded;
}

export function loadNativeStorageBinding() {
  const loaded = loadBinding();
  if (typeof loaded.openStorage !== 'function') throw storageError('NATIVE_ABI_MISMATCH');
  return loaded;
}

export function acquireNativeStorageLock(path, exclusive, timeout) {
  const loaded = loadBinding();
  if (typeof loaded.acquireStorageLock !== 'function') throw storageError('NATIVE_ABI_MISMATCH');
  return loaded.acquireStorageLock(path, exclusive, timeout);
}
