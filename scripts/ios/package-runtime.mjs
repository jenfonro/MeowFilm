import { posix, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { packagePlatformRuntime, parsePlatformArgs } from '../shared/package-runtime-platform.mjs';
import { iosTarget, iosArtifacts, checkIOSMachO, checkIOSSymbols } from './ios-target.mjs';
import { sqliteBuildInputs } from './sqlite-inputs.mjs';
import { validateNodeMobilePolicy } from '../quickjs/native-policy.mjs';
import { lstatSync, readFileSync } from 'node:fs';
import { isDeepStrictEqual } from 'node:util';


function iosNativeCarrier(target) {
  const ios = iosArtifacts(target);
  return {
    receiptPath: ios.receipt, artifactPath: ios.artifact, sdkPath: ios.sdk,
    requiredInputs() {
      return ['scripts/ios/build-ios.mjs', 'scripts/ios/ios-target.mjs',
        'scripts/ios/prepare-ios-runtime.py', 'scripts/ios/ios-node-mobile.json',
        'scripts/ios/sqlite-inputs.mjs', 'native/SQLite/sqlite.json', 'scripts/ios/prepare-ios-sqlite.py'];
    },
    verifyReceipt({ root, receipt, policy, recorded, inputs, helpers }) {
      const { check, readJSON, fileHash, sourcePath, inputFiles, addInput, isObject,
        isSha256: digest, sha256, artifactRecord: artifact } = helpers;
      const artifactPath = ios.artifact;
      check(receipt.platform === 'ios' && receipt.arch === target.arch && isDeepStrictEqual(receipt.target, target),
        'NATIVE_TARGET_MISMATCH', 'Native build target does not match the packaging target');
      const sqlite = sqliteBuildInputs(root, target);
      check(isDeepStrictEqual(receipt.sqlite, sqlite)
        && sqlite.inputs.every(input => recorded.get(input.path) === input.sha256),
      'NATIVE_INPUT_MISMATCH', 'Both Apple storage writers require the same pinned SQLite framework');
      const web = receipt.catWebValues;
      check(artifact(web, ios.catWebValues) && Array.isArray(web.inputs) && web.inputs.length > 0
        && typeof web.license?.path === 'string' && artifact(web.license, web.license.path),
      'INVALID_NATIVE_RECEIPT', 'iOS build must include the Cat Web value bundle and license');
      check(new Set(web.inputs.map(input => input?.path)).size === web.inputs.length
        && web.inputs.every(input => isObject(input) && digest(input.sha256) && recorded.get(input.path) === input.sha256)
        && web.inputs.some(input => input.path === web.license.path && input.sha256 === web.license.sha256),
      'NATIVE_INPUT_MISMATCH', 'Cat Web value inputs differ from the build');
      check(lstatSync(sourcePath(root, web.license.path)).size === web.license.bytes
        && fileHash(root, web.license.path) === web.license.sha256,
      'NATIVE_LICENSE_MISMATCH', 'Cat Web value license changed since build');
      const { value: mobile } = readJSON(root, policy.ios.nodeMobilePolicy);
      validateNodeMobilePolicy(mobile);
      const archive = `.cache/nodejs-mobile/${posix.basename(new URL(mobile.archive.url).pathname)}`;
      check(receipt.nodeMobile?.version === mobile.version
        && receipt.nodeMobile.archiveSha256 === mobile.archive.sha256
        && recorded.get(archive) === mobile.archive.sha256
        && recorded.get(mobile.license.path) === mobile.license.sha256
        && receipt.toolchain?.host?.platform === 'darwin'
        && receipt.toolchain.node === policy.build.node && receipt.toolchain.esbuild === policy.build.esbuild
        && typeof receipt.toolchain.compiler === 'string' && receipt.toolchain.compiler.length > 0
        && typeof receipt.toolchain.xcode === 'string' && receipt.toolchain.xcode.length > 0
        && typeof receipt.toolchain.sdk === 'string' && receipt.toolchain.sdk.length > 0
        && digest(receipt.bindingIdentity)
        && artifact(receipt.frameworkInfo, ios.info) && artifact(receipt.exports, ios.exports),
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
      const { value: symbolAudit } = readJSON(root, ios.exports);
      const { dylibs } = checkIOSMachO(readFileSync(sourcePath(root, artifactPath)), target);
      checkIOSSymbols(symbolAudit.exported, symbolAudit.undefinedSymbols, policy.ios.exports);
      check(isDeepStrictEqual(symbolAudit.exported, [...policy.ios.exports].sort())
        && isDeepStrictEqual(symbolAudit.dylibs, dylibs),
      'NATIVE_TARGET_MISMATCH', 'Framework export or linkage boundary differs from policy');
      // Reconstruct the identity embedded in addon.cc, excluding post-link evidence.
      const identity = {
        schemaVersion: receipt.schemaVersion, abi: receipt.abi, napi: receipt.napi,
        platform: receipt.platform, target: receipt.target, sources: receipt.sources,
        inputs: receipt.inputs, sdk: receipt.sdk, catWebValues: receipt.catWebValues, nodeMobile: receipt.nodeMobile,
        nodeHeaderFiles: receipt.nodeHeaderFiles, sqlite: receipt.sqlite,
        toolchain: Object.fromEntries(Object.entries(receipt.toolchain).filter(([name]) => name !== 'commands')),
      };
      check(sha256(JSON.stringify(identity)) === receipt.bindingIdentity,
        'NATIVE_INPUT_MISMATCH', 'Framework compiled identity does not match its build inputs');
      check(lstatSync(sourcePath(root, receipt.catWebValues.path)).size === receipt.catWebValues.bytes
        && fileHash(root, receipt.catWebValues.path) === receipt.catWebValues.sha256,
      'NATIVE_HASH_MISMATCH', `Build output differs from its receipt: ${receipt.catWebValues.path}`);
    },
    manifestEntry(receipt, node) {
      return {
        path: 'Frameworks/MeowScriptHost.framework/MeowScriptHost',
        fields: {
          target: receipt.target, bindingIdentity: receipt.bindingIdentity,
          integrity: 'pre-sign-sha256; installed-code=app-signature+compiled-identity',
          sqlite: { ...receipt.sqlite.artifact, version: receipt.sqlite.version,
            path: 'Frameworks/MeowSQLite.framework/MeowSQLite' },
          catWebValues: { ...receipt.catWebValues, path: `${node.path}/build/Release/cat-web-values.cjs`,
            license: { ...receipt.catWebValues.license, path: 'licenses/undici-LICENSE.txt' } },
        },
        licenses: [{ ...receipt.catWebValues.license, path: 'licenses/undici-LICENSE.txt' }],
      };
    },
    copyOutputs(copy, receipt, node) {
      copy(receipt.catWebValues.path, `${node.path}/build/Release/cat-web-values.cjs`, receipt.catWebValues.sha256);
      copy(receipt.catWebValues.license.path, 'licenses/undici-LICENSE.txt',
        receipt.catWebValues.license.sha256, undefined, true);
    },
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
    nativeCarrier: iosNativeCarrier(target),
    manifestFields: { target },
    extraFiles: [{ source: 'LICENSES/npm-node-compat-ISC.txt', path: 'licenses/npm-node-compat-ISC.txt', documentation: true }],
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
