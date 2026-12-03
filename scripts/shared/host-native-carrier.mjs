import { nativeBuildScriptInputs } from '../quickjs/native-inputs.mjs';
import { closeSync, openSync, readSync } from 'node:fs';
import { isDeepStrictEqual } from 'node:util';
import {
  NATIVE_ARTIFACT_PATH, NATIVE_RECEIPT_PATH, SOURCE_SDK_PATH,
  STORAGE_ARTIFACT_PATH, STORAGE_RECEIPT_PATH, validateNativePolicy,
} from '../quickjs/native-policy.mjs';

function checkNativeTarget(root, artifact, platform, arch, { sourcePath, check }) {
  const fd = openSync(sourcePath(root, artifact), 'r');
  const bytes = Buffer.alloc(64 * 1024);
  let length;
  try { length = readSync(fd, bytes); } finally { closeSync(fd); }
  let valid = false;
  if (platform === 'linux' && length >= 20 && bytes.subarray(0, 4).equals(Buffer.from([127, 69, 76, 70]))) {
    valid = bytes[4] === 2 && bytes[5] === 1
      && bytes.readUInt16LE(18) === { x64: 62, arm64: 183 }[arch];
  } else if (platform === 'darwin' && length >= 8 && bytes.readUInt32LE(0) === 0xfeedfacf) {
    valid = bytes.readUInt32LE(4) === { x64: 0x01000007, arm64: 0x0100000c }[arch];
  } else if (platform === 'win32' && length >= 64 && bytes.toString('ascii', 0, 2) === 'MZ') {
    const offset = bytes.readUInt32LE(60);
    valid = offset + 6 <= length && bytes.readUInt32LE(offset) === 0x00004550
      && bytes.readUInt16LE(offset + 4) === { x64: 0x8664, arm64: 0xaa64, ia32: 0x014c }[arch];
  }
  check(valid, 'NATIVE_TARGET_MISMATCH', 'Native artifact format/architecture does not match this packaging host');
}


function hostCarrier({ platform, arch, artifactPath, file }) {
  return {
    artifactPath,
    requiredInputs(policy, root) {
      const paths = [validateNativePolicy(policy).nodeHeaders.archivePath];
      const entry = artifactPath === STORAGE_ARTIFACT_PATH ? ['scripts/quickjs/build-native.mjs'] : ['scripts/quickjs/build-native.mjs', 'scripts/quickjs/build-source-sdk.mjs'];
      const extra = artifactPath === STORAGE_ARTIFACT_PATH ? ['packages/storage/binding.gyp'] : ['packages/script-host/binding.gyp'];
      return [...paths, ...nativeBuildScriptInputs(root, entry, extra)];
    },
    verifyReceipt({ root, receipt, policy, recorded, helpers }) {
      const { check } = helpers;
      const { nodeHeaders } = validateNativePolicy(policy);
      check(isDeepStrictEqual(receipt.nodeHeaders, nodeHeaders),
        'INVALID_NATIVE_RECEIPT', 'Build receipt does not match the reviewed Node headers');
      check(receipt.platform === platform && receipt.arch === arch,
        'NATIVE_TARGET_MISMATCH', 'Native build target does not match the packaging target');
      check(recorded.get(nodeHeaders.archivePath) === nodeHeaders.sha256,
        'NATIVE_INPUT_MISMATCH', 'Node headers differ from policy');
      if (artifactPath === STORAGE_ARTIFACT_PATH) {
        for (const path of helpers.inputFiles(root, 'packages/storage/native')) {
          check(recorded.has(path), 'NATIVE_INPUT_MISMATCH', `Build receipt omits an input: ${path}`);
        }
      }
      checkNativeTarget(root, artifactPath, platform, arch, helpers);
    },
    manifestEntry(receipt, node) {
      return { path: `${node.path}/build/Release/${file}`, fields: {}, licenses: [] };
    },
    copyOutputs(copy, receipt, node) {
      copy(artifactPath, `${node.path}/build/Release/${file}`,
        receipt.artifact.sha256, receipt.artifact);
    },
  };
}

export function hostNativeCarriers({ platform = process.platform, arch = process.arch } = {}) {
  return {
    '@meowfilm/script-host': {
      ...hostCarrier({ platform, arch, artifactPath: NATIVE_ARTIFACT_PATH, file: 'script_host_native.node' }),
      receiptPath: NATIVE_RECEIPT_PATH, sdkPath: SOURCE_SDK_PATH,
      portableRealmPath: 'packages/script-host/build/Release/portable-realm.js',
    },
    '@meowfilm/storage': {
      ...hostCarrier({ platform, arch, artifactPath: STORAGE_ARTIFACT_PATH, file: 'storage_native.node' }),
      receiptPath: STORAGE_RECEIPT_PATH,
    },
  };
}
