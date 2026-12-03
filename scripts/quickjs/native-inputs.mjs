import { readFileSync } from 'node:fs';
import { dirname, join, resolve, sep } from 'node:path';
import { sourceReferences } from '../shared/module-policy.mjs';

export const NATIVE_POLICY_PATH = 'scripts/script-host-native.json';

export function nativeBuildScriptInputs(root, entryPaths, extraPaths = []) {
  const found = new Set([NATIVE_POLICY_PATH, ...extraPaths]);
  const visit = path => {
    if (found.has(path)) return;
    found.add(path);
    const source = readFileSync(resolve(root, path), 'utf8');
    for (const { specifier } of sourceReferences(source).imports) {
      if (!specifier.startsWith('.') || !specifier.endsWith('.mjs')) continue;
      const target = join(dirname(path), specifier).split(sep).join('/');
      visit(target);
    }
  };
  for (const path of entryPaths) visit(path);
  return [...found].sort();
}

export function nativeSourceInputs(policy) {
  return Object.values(policy.sources ?? {}).flatMap(source => [
    source.archivePath,
    source.license?.path,
    ...(source.unicodeLicense ? [source.unicodeLicense.path] : []),
  ].filter(Boolean));
}

export function lockedNodeHeaders(policy) {
  const version = policy.build?.node;
  return {
    version,
    url: `https://nodejs.org/dist/v${version}/node-v${version}-headers.tar.gz`,
    checksumsUrl: `https://nodejs.org/dist/v${version}/SHASUMS256.txt`,
    sha256: policy.nodeHeaders?.sha256,
    archivePath: policy.nodeHeaders?.archivePath,
  };
}

export function iosTargetPolicy(policy, sdk, arch) {
  return policy.ios?.targets?.find(target => target.sdk === sdk && target.arch === arch) ?? null;
}
