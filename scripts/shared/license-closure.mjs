import { readFileSync, readdirSync, lstatSync } from 'node:fs';
import { join } from 'node:path';
import { discoverWorkspaces } from './verify-dependency-lock.mjs';
const json = (root, path) => JSON.parse(readFileSync(join(root, path), 'utf8'));
const sorted = values => [...new Set(values)].sort();
const attribution = root => json(root, 'LICENSES/attribution.json');
const LEGAL_FILE = /^(?:LICENSE|LICENCE|COPYING)(?:[.-].*)?$/i;
export function resolveRuntimeAttributionLicenses(root, nodes) {
  const map = attribution(root), result = [...map.project];
  for (const node of nodes) {
    result.push(...(map.workspaces[node.name] ?? []), ...(map.npm[node.name] ?? []));
    if (!node.workspace && !readdirSync(join(root, node.location)).some(name => LEGAL_FILE.test(name)) && !(map.npm[node.name]?.length))
      throw new Error(`Unattributed npm license: ${node.name}`);
  }
  return sorted(result);
}
function npmClosure(workspaces, lock) {
  const result = new Set(), seen = new Set();
  const locate = (from, name) => {
    let current = from;
    while (current) {
      const path = `${current}/node_modules/${name}`;
      if (lock.packages[path]) return path;
      const index = current.lastIndexOf('/node_modules/');
      current = index < 0 ? '' : current.slice(0, index);
    }
    const root = `node_modules/${name}`;
    return lock.packages[root] ? root : undefined;
  };
  const visit = path => {
    if (!path || seen.has(path)) return;
    seen.add(path);
    const entry = lock.packages[path];
    if (!entry) return;
    const name = path.slice(path.lastIndexOf('node_modules/') + 13);
    if (!entry.link) result.add(name);
    for (const dependency of Object.keys(entry.dependencies ?? {})) visit(locate(path, dependency));
  };
  for (const [location, manifest] of workspaces) {
    for (const name of Object.keys(manifest.dependencies ?? {})) visit(locate(location, name));
  }
  return result;
}
export function resolveWindowsLicenses(root) {
  const map = attribution(root), workspaces = discoverWorkspaces(root, json(root, 'package.json'));
  const lock = json(root, 'package-lock.json'), names = npmClosure(workspaces, lock), result = [...map.project];
  for (const manifest of workspaces.values()) result.push(...(map.workspaces[manifest.name] ?? []));
  for (const name of names) result.push(...(map.npm[name] ?? []));
  const node = json(root, 'scripts/windows/node-runtime.json');
  const native = json(root, 'scripts/script-host-native.json');
  result.push(node.licensePath.split('/').at(-1), native.sources.quickjs.license.path.split('/').at(-1),
    native.sources.quickjs.unicodeLicense.path.split('/').at(-1), ...Object.values(native.sources).map(source => source.license.path.split('/').at(-1)),
    ...json(root, 'apps/windows/native/MpvKernel/mpv-kernel.lock.json').licenseFiles,
    ...json(root, 'apps/windows/native/AudioKernel/audio-kernel.lock.json').licenseFiles);
  const packages = json(root, 'apps/windows/app/packages.lock.json').dependencies['net10.0-windows10.0.19041'];
  const visited = new Set();
  const visitNuget = name => { if (visited.has(name)) return; visited.add(name); result.push(...(map.nuget[name] ?? [])); for (const dependency of Object.keys(packages[name]?.dependencies ?? {})) visitNuget(dependency); };
  for (const name of Object.keys(packages)) visitNuget(name);
  result.push(...map.windowsRuntime.dotnet);
  return sorted(result);
}
export function resolveIOSAppResourceLicenses(root) {
  const map = attribution(root), native = json(root, 'scripts/script-host-native.json');
  const result = [...map.project, native.sources.quickjs.license.path.split('/').at(-1), native.sources.quickjs.unicodeLicense.path.split('/').at(-1),
    json(root, 'scripts/ios/ios-node-mobile.json').license.path.split('/').at(-1),
    ...json(root, 'scripts/ios/ios-video-kernel.json').licenseFiles,
    ...json(root, 'scripts/ios/ios-audio-kernel.json').licenseFiles,
    ...Object.keys(json(root, 'scripts/ios/ios-aether-kernel.json').licenses),
    json(root, 'native/SQLite/sqlite.json').licensePath.split('/').at(-1)];
  return sorted(result);
}
export function verifyLicenseInventory(root) {
  const actual = new Set(readdirSync(join(root, 'LICENSES')).filter(name => name !== 'attribution.json' && lstatSync(join(root, 'LICENSES', name)).isFile()));
  const expected = new Set([...resolveWindowsLicenses(root), ...resolveIOSAppResourceLicenses(root)]);
  const missing = [...expected].filter(name => !actual.has(name)), orphan = [...actual].filter(name => !expected.has(name));
  if (missing.length || orphan.length) throw new Error(`License inventory mismatch; missing=${missing.join(',')} orphan=${orphan.join(',')}`);
  return true;
}
