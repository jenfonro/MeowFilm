import { resolve } from 'node:path';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { packagePlatformRuntime, parsePlatformArgs } from '../shared/package-runtime-platform.mjs';
import { hostNativeCarriers } from '../shared/host-native-carrier.mjs';
import { check } from '../shared/package-runtime.mjs';

/**
 * Offline Windows wrapper over the shared platform packager.
 * Adds the bootstrap, thin entry and reviewed Node runtime to the same manifest.
 */
export async function packageWindowsRuntime({
  root = fileURLToPath(new URL('../../', import.meta.url)), product, output, node,
} = {}) {
  const policy = JSON.parse(readFileSync(resolve(root, 'scripts/script-host-native.json'), 'utf8'));
  const runtime = JSON.parse(readFileSync(resolve(root, 'scripts/windows/node-runtime.json'), 'utf8'));
  const digest = path => createHash('sha256').update(readFileSync(path)).digest('hex');
  const nodePath = resolve(node);
  check(digest(nodePath) === runtime.sha256, 'NODE_HASH_MISMATCH', 'Node executable differs from the locked runtime');
  check(digest(resolve(root, 'LICENSES/node-LICENSE.txt')) === runtime.licenseSha256,
    'NODE_LICENSE_MISMATCH', 'Node license differs from the locked runtime');
  return packagePlatformRuntime({
    root,
    product,
    output,
    platform: 'windows',
    manifestPlatform: 'win32',
    label: 'Windows',
    errorPrefix: 'WINDOWS',
    nativeCarriers: hostNativeCarriers({ platform: 'win32', arch: 'x64' }),
    manifestFields: { node: { ...runtime, version: policy.build.node,
      source: `https://nodejs.org/dist/v${policy.build.node}/win-x64/node.exe` } },
    extraFiles: [
      { source: nodePath, path: 'node.exe', sha256: runtime.sha256 },
      { source: 'LICENSES/node-LICENSE.txt', path: 'node-LICENSE.txt', documentation: true,
        sha256: runtime.licenseSha256 },
    ],
  });
}

async function main(args) {
  const options = parsePlatformArgs(
    args,
    ['--product', '--output', '--node'],
    'Usage: node scripts/windows/package-runtime.mjs --product aggregate --output <new absolute directory> --node <node.exe>',
  );
  check(options.node, 'CLI_USAGE', '--node is required');
  const manifest = await packageWindowsRuntime(options);
  console.log(JSON.stringify({
    status: manifest.status, product: manifest.product, transport: manifest.transport,
    entry: manifest.entry, files: manifest.files.length,
  }));
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  main(process.argv.slice(2)).catch(error => {
    console.error(`${error.code ?? 'WINDOWS_PACKAGING_FAILED'}: ${error.message}`);
    process.exitCode = 1;
  });
}
