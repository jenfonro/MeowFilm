import { posix, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { packagePlatformRuntime, parsePlatformArgs } from '../shared/package-runtime-platform.mjs';
import {
  iosTarget, iosArtifacts, checkIOSMachO, checkIOSSymbols, IOS_CARRIERS, iosIdentity,
} from './ios-target.mjs';
import { sqliteBuildInputs } from './sqlite-inputs.mjs';
import { validateNodeMobilePolicy } from '../quickjs/native-policy.mjs';
import { lstatSync, readFileSync } from 'node:fs';
import { isDeepStrictEqual } from 'node:util';


function verifyFramework({ root, receipt, policy, recorded, inputs, helpers }, { target, carrier, paths, extraIdentity }) {
  const { check, readJSON, fileHash, sourcePath, inputFiles, addInput,
    isSha256: digest, sha256, artifactRecord: artifact } = helpers;
  check(receipt.platform === 'ios' && receipt.arch === target.arch && isDeepStrictEqual(receipt.target, target),
    'NATIVE_TARGET_MISMATCH', 'Native build target does not match the packaging target');
  const { value: mobile } = readJSON(root, policy.ios.nodeMobilePolicy);
  validateNodeMobilePolicy(mobile);
  const archive = `.cache/nodejs-mobile/${posix.basename(new URL(mobile.archive.url).pathname)}`;
  check(receipt.nodeMobile?.version === mobile.version
    && receipt.nodeMobile.archiveSha256 === mobile.archive.sha256
    && recorded.get(archive) === mobile.archive.sha256
    && recorded.get(mobile.license.path) === mobile.license.sha256
    && receipt.toolchain?.host?.platform === 'darwin'
    && receipt.toolchain.node === policy.build.node
    && typeof receipt.toolchain.compiler === 'string' && receipt.toolchain.compiler.length > 0
    && typeof receipt.toolchain.xcode === 'string' && receipt.toolchain.xcode.length > 0
    && typeof receipt.toolchain.sdk === 'string' && receipt.toolchain.sdk.length > 0
    && digest(receipt.bindingIdentity)
    && artifact(receipt.frameworkInfo, paths.info) && artifact(receipt.exports, paths.exports),
  'INVALID_NATIVE_RECEIPT', 'iOS build must pin the official Node Mobile, target, tools and framework identity');
  const headerDirectory = '.cache/nodejs-mobile/ios/include/node';
  check(Array.isArray(receipt.nodeHeaderFiles) && receipt.nodeHeaderFiles.length > 0
    && receipt.nodeHeaderFiles.every(input => digest(input.sha256)
      && input.path.startsWith(`${headerDirectory}/`) && recorded.get(input.path) === input.sha256)
    && receipt.nodeHeaderFiles.some(input => input.path === `${headerDirectory}/node_api.h`),
  'NATIVE_INPUT_MISMATCH', 'iOS build must inventory the official Node Mobile headers');
  check(isDeepStrictEqual(receipt.nodeHeaderFiles.map(input => input.path).sort(), inputFiles(root, headerDirectory).sort()),
    'NATIVE_INPUT_MISMATCH', 'Node Mobile header membership changed since build');
  for (const input of [receipt.frameworkInfo, receipt.exports]) {
    check(lstatSync(sourcePath(root, input.path)).size === input.bytes && fileHash(root, input.path) === input.sha256,
      'NATIVE_HASH_MISMATCH', 'Framework metadata changed since build');
    addInput(inputs, { path: input.path, sha256: input.sha256 });
  }
  const { value: symbolAudit } = readJSON(root, paths.exports);
  const { dylibs } = checkIOSMachO(readFileSync(sourcePath(root, paths.artifact)), target, carrier);
  checkIOSSymbols(symbolAudit.exported, symbolAudit.undefinedSymbols, policy.ios.exports);
  check(isDeepStrictEqual(symbolAudit.exported, [...policy.ios.exports].sort())
    && isDeepStrictEqual(symbolAudit.dylibs, dylibs),
  'NATIVE_TARGET_MISMATCH', 'Framework export or linkage boundary differs from policy');
  const identity = iosIdentity({ ...receipt,
    toolchain: Object.fromEntries(Object.entries(receipt.toolchain).filter(([name]) => name !== 'commands')) },
  extraIdentity(receipt));
  check(sha256(JSON.stringify(identity)) === receipt.bindingIdentity,
    'NATIVE_INPUT_MISMATCH', 'Framework compiled identity does not match its build inputs');
}

function iosScriptHostCarrier(target) {
  const ios = iosArtifacts(target), paths = ios.scriptHost, carrier = IOS_CARRIERS.scriptHost;
  return {
    receiptPath: paths.receipt, artifactPath: paths.artifact, sdkPath: paths.sdk,
    requiredInputs() {
      return ['scripts/ios/build-ios.mjs', 'scripts/ios/ios-target.mjs',
        'scripts/ios/prepare-ios-runtime.py', 'scripts/ios/ios-node-mobile.json'];
    },
    verifyReceipt(context) {
      verifyFramework(context, { target, carrier, paths,
        extraIdentity: receipt => ({ sources: receipt.sources, sdk: receipt.sdk, catWebValues: receipt.catWebValues }) });
      const { root, receipt, recorded, policy, helpers } = context;
      const { check, fileHash, sourcePath, isObject,
        isSha256: digest, artifactRecord: artifact } = helpers;
      const web = receipt.catWebValues;
      check(artifact(web, paths.catWebValues) && Array.isArray(web.inputs) && web.inputs.length > 0
        && typeof web.license?.path === 'string' && artifact(web.license, web.license.path),
      'INVALID_NATIVE_RECEIPT', 'iOS build must include the Cat Web value bundle and license');
      check(new Set(web.inputs.map(input => input?.path)).size === web.inputs.length
        && web.inputs.every(input => isObject(input) && digest(input.sha256) && recorded.get(input.path) === input.sha256)
        && web.inputs.some(input => input.path === web.license.path && input.sha256 === web.license.sha256),
      'NATIVE_INPUT_MISMATCH', 'Cat Web value inputs differ from the build');
      check(lstatSync(sourcePath(root, web.license.path)).size === web.license.bytes
        && fileHash(root, web.license.path) === web.license.sha256,
      'NATIVE_LICENSE_MISMATCH', 'Cat Web value license changed since build');
      check(lstatSync(sourcePath(root, receipt.catWebValues.path)).size === receipt.catWebValues.bytes
        && fileHash(root, receipt.catWebValues.path) === receipt.catWebValues.sha256,
      'NATIVE_HASH_MISMATCH', `Build output differs from its receipt: ${receipt.catWebValues.path}`);
      check(receipt.toolchain.esbuild === policy.build.esbuild,
        'INVALID_NATIVE_RECEIPT', 'ScriptHost build esbuild version differs from policy');
    },
    manifestEntry(receipt, node) {
      return {
        path: `Frameworks/${carrier.name}.framework/${carrier.name}`,
        fields: { target: receipt.target, bindingIdentity: receipt.bindingIdentity,
          integrity: 'pre-sign-sha256; installed-code=app-signature+compiled-identity',
          catWebValues: { ...receipt.catWebValues, path: `${node.path}/build/Release/cat-web-values.cjs`,
            license: { ...receipt.catWebValues.license, path: 'licenses/undici-LICENSE.txt' } } },
        licenses: [{ ...receipt.catWebValues.license, path: 'licenses/undici-LICENSE.txt' }],
      };
    },
    copyOutputs(copy, receipt, node) {
      copy(receipt.catWebValues.path, `${node.path}/build/Release/cat-web-values.cjs`, receipt.catWebValues.sha256);
      copy(receipt.catWebValues.license.path, 'licenses/undici-LICENSE.txt', receipt.catWebValues.license.sha256, undefined, true);
    },
  };
}

function iosStorageCarrier(target) {
  const ios = iosArtifacts(target), paths = ios.storage, carrier = IOS_CARRIERS.storage;
  return {
    receiptPath: paths.receipt, artifactPath: paths.artifact,
    requiredInputs() {
      return ['scripts/quickjs/build-native.mjs', 'scripts/quickjs/native-inputs.mjs',
        'scripts/quickjs/native-policy.mjs', 'scripts/shared/dependency-download.mjs',
        'scripts/shared/build-utils.mjs', 'scripts/ios/build-storage-native.mjs', 'scripts/ios/build-ios.mjs',
        'scripts/ios/ios-target.mjs', 'scripts/ios/prepare-ios-runtime.py', 'scripts/ios/ios-node-mobile.json',
        'scripts/ios/sqlite-inputs.mjs', 'scripts/ios/prepare-ios-sqlite.py', 'native/SQLite/sqlite.json',
        'scripts/script-host-native.json', 'packages/storage/binding.gyp'];
    },
    verifyReceipt(context) {
      const { root, receipt, recorded, helpers } = context, { check, inputFiles } = helpers;
      for (const path of inputFiles(root, 'packages/storage/native')) {
        check(recorded.has(path), 'NATIVE_INPUT_MISMATCH', `Build receipt omits an input: ${path}`);
      }
      verifyFramework(context, { target, carrier, paths, extraIdentity: value => ({ sqlite: value.sqlite }) });
      const sqlite = sqliteBuildInputs(root, target);
      check(isDeepStrictEqual(receipt.sqlite, sqlite)
        && sqlite.inputs.every(input => recorded.get(input.path) === input.sha256),
      'NATIVE_INPUT_MISMATCH', 'MeowStorageNative requires the pinned MeowSQLite framework');
    },
    manifestEntry(receipt) {
      return { path: `Frameworks/${carrier.name}.framework/${carrier.name}`,
        fields: { target: receipt.target, bindingIdentity: receipt.bindingIdentity,
          integrity: 'pre-sign-sha256; installed-code=app-signature+compiled-identity',
          sqlite: { ...receipt.sqlite.artifact, version: receipt.sqlite.version,
            path: 'Frameworks/MeowSQLite.framework/MeowSQLite' } },
        licenses: [] };
    },
    copyOutputs() {},
  };
}

/**
 * Offline iOS wrapper over the shared platform packager.
 * The App embeds the result as a code-signed resource; Node Mobile is not part of this payload.
 */
export async function packageIOSRuntime({
  root = fileURLToPath(new URL('../../', import.meta.url)), product, output, sdk, arch,
} = {}) {
  const target = iosTarget(sdk, arch);
  return packagePlatformRuntime({
    root,
    product,
    output,
    platform: 'ios',
    manifestPlatform: 'ios',
    label: 'iOS',
    errorPrefix: 'IOS',
    nativeCarriers: {
      '@meowfilm/script-host': iosScriptHostCarrier(target),
      '@meowfilm/storage': iosStorageCarrier(target),
    },
    manifestFields: { target },
    extraFiles: [
      { source: 'LICENSES/npm-node-compat-MIT.txt', path: 'licenses/npm-node-compat-MIT.txt', documentation: true },
      { source: 'LICENSES/npm-node-compat-ISC.txt', path: 'licenses/npm-node-compat-ISC.txt', documentation: true },
    ],
  });
}

async function main(args) {
  const options = parsePlatformArgs(
    args,
    ['--product', '--output', '--sdk', '--arch'],
    'Usage: node scripts/ios/package-runtime.mjs --product aggregate --sdk <sdk> --arch <arch> --output <new absolute directory>',
  );
  const manifest = await packageIOSRuntime(options);
  console.log(JSON.stringify({
    status: manifest.status, product: manifest.product, transport: manifest.transport,
    entry: manifest.entry, files: manifest.files.length,
  }));
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  main(process.argv.slice(2)).catch(error => {
    console.error(`${error.code ?? 'IOS_PACKAGING_FAILED'}: ${error.message}`);
    process.exitCode = 1;
  });
}
