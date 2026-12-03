import { createHash } from 'node:crypto';
import { spawn } from 'node:child_process';
import { lstat, readFile, readdir } from 'node:fs/promises';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isDeepStrictEqual } from 'node:util';
import { nativeSourceInputs, nativeBuildScriptInputs } from '../quickjs/native-inputs.mjs';
import {
  NATIVE_POLICY_PATH, NATIVE_ARTIFACT_PATH, NATIVE_RECEIPT_PATH, SOURCE_SDK_PATH, PORTABLE_REALM_PATH,
  STORAGE_ARTIFACT_PATH, STORAGE_RECEIPT_PATH, validateNativePolicy,
} from '../quickjs/native-policy.mjs';

const repository = fileURLToPath(new URL('../../', import.meta.url));
const hash = bytes => createHash('sha256').update(bytes).digest('hex');

async function inventory(root, directory, required) {
  for (const item of await readdir(resolve(root, directory), { withFileTypes: true })) {
    const path = `${directory}/${item.name}`;
    if (item.isDirectory()) await inventory(root, path, required);
    else if (item.isFile()) required.push(path);
    else throw new Error('Invalid native input');
  }
}

async function filesStale(root, entries) {
  for (const input of entries) {
    if (typeof input.path !== 'string' || input.path.split('/').some(part =>
      !part || part === '.' || part === '..' || /[\\:\u0000-\u001f]/.test(part))) return true;
    const path = resolve(root, input.path), stat = await lstat(path);
    if (!stat.isFile() || stat.isSymbolicLink()
        || input.bytes !== undefined && input.bytes !== stat.size
        || hash(await readFile(path)) !== input.sha256) return true;
  }
  return false;
}

// A freshness check only. The common packager remains the authority for native
// trust, ABI, source inventory, licenses and emitted payloads.
async function scriptHostNeedsBuild(root) {
  try {
    const policy = JSON.parse(await readFile(resolve(root, NATIVE_POLICY_PATH), 'utf8'));
    const { sources, nodeHeaders } = validateNativePolicy(policy);
    const receipt = JSON.parse(await readFile(resolve(root, NATIVE_RECEIPT_PATH), 'utf8'));
    if (receipt.schemaVersion !== 1
        || receipt.platform !== process.platform || receipt.arch !== process.arch
        || receipt.abi !== policy.abi || receipt.napi !== policy.napi
        || !isDeepStrictEqual(receipt.sources, sources)
        || !isDeepStrictEqual(receipt.nodeHeaders, nodeHeaders)
        || receipt.toolchain?.node !== process.versions.node
        || receipt.toolchain?.nodeGyp !== policy.build.nodeGyp
        || receipt.toolchain?.esbuild !== policy.build.esbuild
        || !Array.isArray(receipt.inputs)) return true;
    const recorded = new Map(receipt.inputs.map(input => [input.path, input.sha256]));
    const required = [NATIVE_POLICY_PATH, 'package.json', 'package-lock.json',
      'scripts/quickjs/build-source-sdk.mjs', ...nativeBuildScriptInputs(root, ['scripts/quickjs/build-native.mjs', 'scripts/quickjs/build-source-sdk.mjs'], ['packages/script-host/binding.gyp']),
      ...policy.patches.map(input => input.path), nodeHeaders.archivePath,
      ...nativeSourceInputs(policy)];
    for (const directory of policy.inputDirectories) await inventory(root, directory, required);
    if (recorded.size !== receipt.inputs.length || required.some(path => !recorded.has(path))) return true;
    if (policy.patches.some(patch => recorded.get(patch.path) !== patch.sha256)) return true;
    const inputs = [...receipt.inputs, receipt.artifact, receipt.sdk, receipt.portableRealm];
    if (receipt.artifact?.path !== NATIVE_ARTIFACT_PATH || receipt.sdk?.path !== SOURCE_SDK_PATH
        || receipt.portableRealm?.path !== PORTABLE_REALM_PATH) return true;
    return await filesStale(root, inputs);
  } catch { return true; }
}

async function storageNeedsBuild(root) {
  try {
    const policy = JSON.parse(await readFile(resolve(root, NATIVE_POLICY_PATH), 'utf8'));
    const { nodeHeaders } = validateNativePolicy(policy);
    const receipt = JSON.parse(await readFile(resolve(root, STORAGE_RECEIPT_PATH), 'utf8'));
    if (receipt.schemaVersion !== 1
        || receipt.platform !== process.platform || receipt.arch !== process.arch
        || receipt.abi !== policy.abi || receipt.napi !== policy.napi
        || !isDeepStrictEqual(receipt.nodeHeaders, nodeHeaders)
        || receipt.toolchain?.node !== process.versions.node
        || receipt.toolchain?.nodeGyp !== policy.build.nodeGyp
        || receipt.artifact?.path !== STORAGE_ARTIFACT_PATH
        || !Array.isArray(receipt.inputs)) return true;
    const recorded = new Map(receipt.inputs.map(input => [input.path, input.sha256]));
    const required = ['package.json', 'package-lock.json', ...nativeBuildScriptInputs(root, ['scripts/quickjs/build-native.mjs'], ['packages/storage/binding.gyp']),
      nodeHeaders.archivePath];
    for (const directory of policy.storage.inputDirectories) await inventory(root, directory, required);
    if (recorded.size !== receipt.inputs.length || required.some(path => !recorded.has(path))) return true;
    return await filesStale(root, [...receipt.inputs, receipt.artifact]);
  } catch { return true; }
}

export async function runtimeNativeNeedsBuild(root = repository) {
  return await scriptHostNeedsBuild(root) || await storageNeedsBuild(root);
}

export async function ensureRuntimeNative({ root = repository } = {}) {
  const policy = JSON.parse(await readFile(resolve(root, NATIVE_POLICY_PATH), 'utf8'));
  validateNativePolicy(policy);
  if (process.versions.node !== policy.build.node) {
    throw new Error(`Native runtime requires Node ${policy.build.node}; found ${process.versions.node}`);
  }
  if (!await runtimeNativeNeedsBuild(root)) return { built: false };
  await new Promise((resolveBuild, reject) => {
    const child = spawn(process.execPath, [resolve(root, 'scripts/quickjs/build-native.mjs')], {
      cwd: root, stdio: 'inherit', windowsHide: true,
    });
    child.once('error', reject);
    child.once('exit', (code, signal) => {
      if (code === 0) resolveBuild();
      else reject(Object.assign(new Error(`Native runtime build failed (${code === null ? `signal ${signal}` : `exit ${code}`})`),
        { exitCode: code ?? 1 }));
    });
  });
  // A successful command without a current receipt is not a prepared runtime.
  if (await runtimeNativeNeedsBuild(root)) throw new Error('Native runtime build produced no current receipt');
  return { built: true };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  ensureRuntimeNative().catch(error => {
    console.error(error.message);
    process.exitCode = error.exitCode ?? 1;
  });
}
