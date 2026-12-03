import { createHash } from 'node:crypto';
import { access, mkdir, readFile, rename, writeFile } from 'node:fs/promises';
import { basename, dirname, resolve } from 'node:path';
import { root, policy, commands, run, files, hashInputs, artifact, unchanged, loadedBuildInputs } from '../quickjs/build-native.mjs';
import { IOS_CARRIERS, checkIOSMachO, checkIOSSymbols, frameworkInfoPlist, bindingIdentityHeader, iosIdentity } from './ios-target.mjs';
import { sqliteBuildInputs } from './sqlite-inputs.mjs';
import { nativeBuildScriptInputs } from '../quickjs/native-inputs.mjs';

const hash = data => createHash('sha256').update(data).digest('hex');
const exists = path => access(path).then(() => true, () => false);
const loadedStorageInputs = await hashInputs(nativeBuildScriptInputs(root, ['scripts/ios/build-storage-native.mjs', 'scripts/ios/build-ios.mjs'], ['packages/storage/binding.gyp', 'scripts/ios/prepare-ios-sqlite.py', 'native/SQLite/sqlite.json', 'scripts/ios/ios-node-mobile.json']));

export async function buildStorageNative({ target, paths, mobile, toolchain, compiler, sdkRoot, flags }) {
  const directory = resolve(root, paths.directory);
  await mkdir(resolve(directory, 'build/Release'), { recursive: true });
  await run('python3', ['-I', '-B', 'scripts/ios/prepare-ios-sqlite.py',
    '--target', target.sdk === 'iphoneos' ? 'ios-arm64' : 'ios-simulator']);
  const sqlite = sqliteBuildInputs(root, target);
  const gyp = JSON.parse(await readFile(resolve(root, 'packages/storage/binding.gyp'), 'utf8'));
  const sources = [...gyp.targets.find(item => item.target_name === 'storage_native').sources
    .filter(item => item !== 'native/storage-lock.cc'), 'native/sqlite-storage.cc'];
  const nativeInputs = await files('packages/storage/native');
  const before = await hashInputs([
    'package.json', 'package-lock.json', 'scripts/quickjs/build-native.mjs', 'scripts/quickjs/native-inputs.mjs',
    'scripts/quickjs/native-policy.mjs', 'scripts/shared/dependency-download.mjs', 'scripts/shared/build-utils.mjs',
    ...loadedStorageInputs.map(input => input.path), 'scripts/ios/prepare-ios-runtime.py', 'scripts/ios/ios-node-mobile.json',
    ...nativeInputs, ...mobile.inputs.map(input => input.path), ...sqlite.inputs.map(input => input.path),
  ]);
  const beforeMap = new Map(before.map(input => [input.path, input.sha256]));
  await unchanged([...loadedBuildInputs, ...loadedStorageInputs]);
  for (const input of mobile.inputs) {
    if (beforeMap.get(input.path) !== input.sha256) throw new Error('Node Mobile input changed');
  }
  const identity = iosIdentity({ schemaVersion: 1, abi: policy.abi, napi: policy.napi, platform: 'ios', target,
    inputs: before, nodeMobile: mobile.identity, nodeHeaderFiles: mobile.headers, toolchain }, { sqlite });
  const bindingIdentity = hash(JSON.stringify(identity));
  await writeFile(resolve(directory, 'binding-identity.h'), bindingIdentityHeader(bindingIdentity, target));
  const headers = [directory, resolve(root, mobile.headerDirectory), resolve(root, sqlite.framework, 'Headers')]
    .flatMap(path => ['-I', path]);
  const objectDirectory = resolve(directory, 'obj');
  await mkdir(objectDirectory, { recursive: true });
  const objects = [];
  for (const input of sources) {
    const source = resolve(root, 'packages/storage', input);
    const object = resolve(objectDirectory, `${basename(source)}.o`);
    const args = [...flags, ...headers, '-DNAPI_VERSION=8', '-DNODE_GYP_MODULE_NAME=storage_native',
      '-DMEOW_IOS_FRAMEWORK=1', '-std=c++17', '-fvisibility-inlines-hidden', '-c', source, '-o', object];
    const stamp = `${object}.json`;
    const inputIdentity = hash(JSON.stringify({
      compiler: toolchain.compiler, args,
      inputs: before.filter(item => item.path.startsWith('packages/storage/native/')
        || item.path.startsWith(mobile.headerDirectory + '/') || sqlite.inputs.some(own => own.path === item.path)),
      ...(source.endsWith('/addon.cc') ? { bindingIdentity } : {}),
    }));
    if (!await exists(object) || !await exists(stamp) || await readFile(stamp, 'utf8') !== inputIdentity) {
      await run(compiler, args);
      await writeFile(stamp, inputIdentity);
    }
    objects.push(object);
  }
  const exportsFile = resolve(directory, 'exports.txt');
  await writeFile(exportsFile, policy.ios.exports.join('\n') + '\n');
  await mkdir(resolve(root, paths.framework), { recursive: true });
  const temporary = resolve(directory, 'MeowStorageNative.partial');
  await run(compiler, [...flags, '-dynamiclib', '-std=c++17', ...objects, '-lc++',
    '-F', resolve(root, dirname(sqlite.framework)), '-framework', 'MeowSQLite',
    '-F', resolve(root, mobile.frameworkDirectory), '-framework', 'NodeMobile',
    '-Wl,-twolevel_namespace', '-Wl,-undefined,error', '-Wl,-no_implicit_dylibs',
    `-Wl,-exported_symbols_list,${exportsFile}`,
    '-Wl,-install_name,@rpath/MeowStorageNative.framework/MeowStorageNative',
    `-Wl,-map,${resolve(directory, 'link-map.txt')}`, '-o', temporary]);
  const { dylibs } = checkIOSMachO(await readFile(temporary), target, IOS_CARRIERS.storage);
  const exported = (await run('xcrun', ['nm', '-gjU', temporary], root, true)).split(/\r?\n/).filter(Boolean).sort();
  const undefinedSymbols = await run('xcrun', ['nm', '-m', '-u', temporary], root, true);
  checkIOSSymbols(exported, undefinedSymbols, policy.ios.exports);
  await writeFile(resolve(root, paths.exports), JSON.stringify({ exported, dylibs, undefinedSymbols }, null, 2) + '\n');
  await writeFile(resolve(root, paths.info), frameworkInfoPlist(IOS_CARRIERS.storage, target));
  await unchanged(before);
  await rename(temporary, resolve(root, paths.artifact));
  const receipt = { ...identity, arch: target.arch, bindingIdentity, artifact: await artifact(paths.artifact),
    frameworkInfo: await artifact(paths.info), exports: await artifact(paths.exports),
    toolchain: { ...toolchain, commands } };
  const partial = resolve(directory, 'build/Release/storage-native.json.partial');
  await writeFile(partial, JSON.stringify(receipt, null, 2) + '\n');
  await rename(partial, resolve(root, paths.receipt));
  console.log(`Built ${paths.artifact} ${receipt.artifact.sha256}`);
  return receipt;
}
