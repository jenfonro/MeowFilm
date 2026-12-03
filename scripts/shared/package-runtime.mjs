import {
  closeSync, constants, fstatSync, fsyncSync, ftruncateSync, lstatSync,
  mkdirSync, openSync, readFileSync, readdirSync, readSync, realpathSync, writeSync,
} from 'node:fs';
import { createHash } from 'node:crypto';
import { dirname, isAbsolute, join, matchesGlob, parse, posix, relative, resolve, sep } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { isDeepStrictEqual } from 'node:util';
import { isBuiltin } from 'node:module';
import { packageNameFromSpecifier, sourceReferences, publicPackageImport,
  workspaceMap } from './module-policy.mjs';
import { discoverRuntimeSource, runtimeOutputPath } from './runtime-source.mjs';
import { discoverWorkspaces } from './verify-dependency-lock.mjs';
import { nativeSourceInputs } from '../quickjs/native-inputs.mjs';
import { resolveRuntimeAttributionLicenses } from './license-closure.mjs';
import {
  NATIVE_POLICY_PATH, isSha256, validateNativePolicy,
} from '../quickjs/native-policy.mjs';
import { hostNativeCarriers } from './host-native-carrier.mjs';
import { inside, treeHashSync } from './build-utils.mjs';

const MANIFEST = 'runtime-manifest.json';
const SHARED_SOURCE = 'apps/runtime';
const NATIVE_POLICY = NATIVE_POLICY_PATH;
const OMIT_DIRECTORIES = new Set([
  'node_modules', 'test', 'tests', '__tests__', 'fixtures', '__fixtures__', '__mocks__',
  'coverage', 'benchmark', 'benchmarks', 'example', 'examples',
]);
const NATIVE_FILE = /(?:\.(?:node|dll|dylib|so(?:\.\d+)*|exe|a|o|wasm|framework|xcframework)|^binding\.gyp)$/i;
const LEGAL_FILE = /^(?:\.?licen[cs]e[sd]?|notice|copying|copyright|authors|third[-_]?party|sources)(?:[._-]|$)/i;
const DOCUMENTATION_FILE = /^(?:readme|changelog|history)(?:[._-]|$)/i;
const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value);
export const compare = (a, b) => a < b ? -1 : a > b ? 1 : 0;
const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');

export function check(condition, code, message) {
  if (!condition) throw Object.assign(new Error(message), { code });
}

function safeSegment(part, globs = false) {
  return part !== '' && part !== '.' && part !== '..'
    && !/[\\:\u0000-\u001f\u007f<>"|]/.test(part)
    && (globs || !/[?*[\]{}!]/.test(part))
    && !/[. ]$/.test(part)
    && !/^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(part);
}

export function safeRelative(value, globs = false) {
  check(typeof value === 'string' && value.split('/').every(part => safeSegment(part, globs)),
    'UNSAFE_PATH', `Unsafe relative path: ${String(value)}`);
  return value;
}

function packageName(value) {
  check(typeof value === 'string'
    && /^(?:@[a-z0-9][a-z0-9._-]*\/)?[a-z0-9][a-z0-9._-]*$/.test(value),
  'INVALID_PACKAGE_NAME', `Invalid package name: ${String(value)}`);
  return safeRelative(value);
}

function statOrMissing(path) {
  try { return lstatSync(path); }
  catch (error) { if (error.code === 'ENOENT') return null; throw error; }
}

// All source paths except the explicitly checked root workspace links must be real
// files/directories. Reject even in-tree links rather than silently changing identity.
function sourcePath(root, location, allowMissing = false) {
  safeRelative(location);
  let current = root;
  const parts = location.split('/');
  for (let i = 0; i < parts.length; i++) {
    current = join(current, parts[i]);
    const stat = statOrMissing(current);
    if (!stat && allowMissing) return null;
    check(stat, 'MISSING_SOURCE', `Missing source: ${location}`);
    check(!stat.isSymbolicLink(), 'UNSAFE_SYMLINK', `Source symlink is not allowed: ${location}`);
    check(i === parts.length - 1 || stat.isDirectory(), 'UNSAFE_PATH', `Not a directory: ${location}`);
  }
  check(inside(root, realpathSync(current)), 'UNSAFE_PATH', `Source escapes root: ${location}`);
  return current;
}

function readJSON(root, location) {
  const file = sourcePath(root, location);
  check(lstatSync(file).isFile(), 'INVALID_SOURCE', `Not a regular file: ${location}`);
  const bytes = readFileSync(file);
  let value;
  try { value = JSON.parse(bytes.toString('utf8')); }
  catch { check(false, 'INVALID_JSON', `Invalid JSON: ${location}`); }
  check(isObject(value), 'INVALID_JSON', `Expected JSON object: ${location}`);
  return { value, hash: sha256(bytes) };
}

function addInput(inputs, input) {
  const previous = inputs.find(value => value.path === input.path);
  check(!previous || previous.sha256 === input.sha256,
    'SOURCE_CHANGED', `${input.path} has inconsistent input hashes`);
  if (!previous) inputs.push(input);
}

function fileHash(root, location) {
  const file = sourcePath(root, location);
  const fd = openSync(file, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
  try {
    check(fstatSync(fd).isFile(), 'INVALID_SOURCE', `Not a regular file: ${location}`);
    const hash = createHash('sha256'), buffer = Buffer.alloc(64 * 1024);
    let count;
    while ((count = readSync(fd, buffer, 0, buffer.length, null)) !== 0) {
      hash.update(buffer.subarray(0, count));
    }
    return hash.digest('hex');
  } finally { closeSync(fd); }
}

const isArtifact = (value, path) => isObject(value) && value.path === path
  && Number.isSafeInteger(value.bytes) && value.bytes > 0 && isSha256(value.sha256);

function inputFiles(root, location) {
  return readdirSync(sourcePath(root, location), { withFileTypes: true }).flatMap(item => {
    const path = `${location}/${item.name}`;
    check(!item.isSymbolicLink(), 'UNSAFE_SYMLINK', `Native input symlink is not allowed: ${path}`);
    if (item.isDirectory()) return inputFiles(root, path);
    check(item.isFile(), 'INVALID_SOURCE', `Not a regular native input: ${path}`);
    return [path];
  });
}

function recordedInputs(receipt) {
  const recorded = new Map();
  for (const input of receipt.inputs) {
    check(isObject(input) && isSha256(input.sha256), 'INVALID_NATIVE_RECEIPT', 'Malformed native build input');
    safeRelative(input.path);
    check(!recorded.has(input.path), 'INVALID_NATIVE_RECEIPT', `Duplicate native build input: ${input.path}`);
    recorded.set(input.path, input.sha256);
  }
  return recorded;
}

function bindReceipt(root, inputs, recorded, outputs, receiptPath, receiptHash) {
  for (const [path, sha256] of recorded) {
    check(fileHash(root, path) === sha256, 'NATIVE_INPUT_MISMATCH', `Native input changed since the build: ${path}`);
    addInput(inputs, { path, sha256 });
  }
  for (const value of outputs) {
    check(lstatSync(sourcePath(root, value.path)).size === value.bytes
      && fileHash(root, value.path) === value.sha256,
    'NATIVE_HASH_MISMATCH', `Build output differs from its receipt: ${value.path}`);
  }
  addInput(inputs, { path: receiptPath, sha256: receiptHash });
}

function trustedScriptHostNative(root, inputs, carrier) {
  const { value: policy, hash: policyHash } = readJSON(root, NATIVE_POLICY);
  const { sources } = validateNativePolicy(policy);
  const { receiptPath, artifactPath, sdkPath, portableRealmPath } = carrier;
  const { value: receipt, hash: receiptHash } = readJSON(root, receiptPath);
  for (const [name, source] of Object.entries(policy.sources)) {
    check(fileHash(root, source.license.path) === source.license.sha256,
      'NATIVE_LICENSE_MISMATCH', `Native license does not match policy: ${name}`);
  }
  const unicode = policy.sources.quickjs.unicodeLicense;
  check(fileHash(root, unicode.path) === unicode.sha256,
    'NATIVE_LICENSE_MISMATCH', 'QuickJS Unicode license differs from policy');
  check(receipt.schemaVersion === 1 && receipt.abi === policy.abi && receipt.napi === policy.napi
    && isDeepStrictEqual(receipt.sources, sources)
    && isObject(receipt.sourceTrees)
    && isArtifact(receipt.artifact, artifactPath) && isArtifact(receipt.sdk, sdkPath)
    && isArtifact(receipt.portableRealm, portableRealmPath)
    && Array.isArray(receipt.inputs) && receipt.inputs.length > 0,
  'INVALID_NATIVE_RECEIPT', 'Build receipt does not match the reviewed native policy');
  check(Number(process.versions.napi) >= receipt.napi,
    'NATIVE_TARGET_MISMATCH', 'Native build requires a newer N-API runtime');
  const recorded = recordedInputs(receipt);
  const required = [
    NATIVE_POLICY, 'packages/script-host/binding.gyp', 'scripts/quickjs/build-native.mjs',
    'scripts/quickjs/build-source-sdk.mjs', 'package.json', 'package-lock.json',
    ...carrier.requiredInputs(policy, root),
    ...policy.patches.map(input => input.path),
    ...nativeSourceInputs(policy),
    ...policy.inputDirectories.flatMap(path => inputFiles(root, safeRelative(path))),
  ];
  for (const path of required) {
    check(recorded.has(path), 'NATIVE_INPUT_MISMATCH', `Build receipt omits an input: ${path}`);
  }
  for (const source of Object.values(policy.sources)) {
    check(recorded.get(source.archivePath) === source.sha256
      && recorded.get(source.license.path) === source.license.sha256,
    'NATIVE_INPUT_MISMATCH', `Build source differs from policy: ${source.version}`);
  }
  for (const [name, source] of Object.entries(policy.sources)) {
    const tree = receipt.sourceTrees[name];
    check(tree?.path === source.sourcePath && Array.isArray(tree.files) && tree.files.length > 0
      && new Set(tree.files).size === tree.files.length
      && tree.files.every(path => typeof path === 'string' && path.startsWith(`${source.sourcePath}/`)
        && recorded.has(path)),
    'NATIVE_INPUT_MISMATCH', `Build receipt omits the native source inventory: ${name}`);
    if (source.treeSha256) {
      check(treeHashSync(sourcePath(root, source.sourcePath)) === source.treeSha256, 'NATIVE_INPUT_MISMATCH', 'Shared QuickJS source tree differs');
      const actual = inputFiles(root, safeRelative(source.sourcePath)).sort();
      check(isDeepStrictEqual([...tree.files].sort(), actual) && actual.every(path => recorded.get(path) === fileHash(root, path)), 'NATIVE_INPUT_MISMATCH', 'Shared QuickJS source inventory differs');
    }
  }
  carrier.verifyReceipt({ root, receipt, policy, recorded, inputs,
    helpers: { check, readJSON, fileHash, sourcePath, inputFiles, addInput, isObject, isSha256, sha256,
      artifactRecord: isArtifact } });
  check(recorded.get(NATIVE_POLICY) === policyHash && policy.patches.every(patch =>
    recorded.get(patch.path) === patch.sha256),
  'NATIVE_INPUT_MISMATCH', 'Native policy or patches changed since the build');
  bindReceipt(root, inputs, recorded, [receipt.artifact, receipt.sdk, receipt.portableRealm], receiptPath, receiptHash);
  return { policy, receipt, receiptHash, receiptPath };
}

function trustedStorageNative(root, inputs, carrier) {
  const { value: policy, hash: policyHash } = readJSON(root, NATIVE_POLICY);
  validateNativePolicy(policy);
  const { receiptPath, artifactPath } = carrier;
  const { value: receipt, hash: receiptHash } = readJSON(root, receiptPath);
  check(receipt.schemaVersion === 1 && receipt.abi === policy.abi && receipt.napi === policy.napi
    && isArtifact(receipt.artifact, artifactPath)
    && Array.isArray(receipt.inputs) && receipt.inputs.length > 0,
  'INVALID_NATIVE_RECEIPT', 'Storage build receipt does not match the reviewed native policy');
  check(Number(process.versions.napi) >= receipt.napi,
    'NATIVE_TARGET_MISMATCH', 'Native build requires a newer N-API runtime');
  const recorded = recordedInputs(receipt);
  // Each carrier's build records the shared package manifests and its own build inputs.
  const required = ['package.json', 'package-lock.json', ...carrier.requiredInputs(policy, root)];
  for (const path of required) {
    check(recorded.has(path), 'NATIVE_INPUT_MISMATCH', `Build receipt omits an input: ${path}`);
  }
  carrier.verifyReceipt({ root, receipt, policy, recorded, inputs,
    helpers: { check, readJSON, fileHash, sourcePath, inputFiles, addInput, isObject, isSha256, sha256,
      artifactRecord: isArtifact } });
  check(recorded.get(NATIVE_POLICY) === policyHash, 'NATIVE_INPUT_MISMATCH', 'Native policy changed since the build');
  bindReceipt(root, inputs, recorded, [receipt.artifact], receiptPath, receiptHash);
  return { policy, receipt, receiptHash, receiptPath };
}

function describeScriptHostNative(node, entry) {
  const { receipt, policy } = node.nativeBuild;
  return { package: node.name, version: node.version,
    ...receipt.artifact, ...entry.fields, path: entry.path,
    platform: receipt.platform, arch: receipt.arch, abi: receipt.abi, napi: receipt.napi,
    sources: receipt.sources, patches: policy.patches,
    sdk: { ...receipt.sdk, path: `${node.path}/build/Release/source-sdk.js` },
    portableRealm: { ...receipt.portableRealm, path: `${node.path}/build/Release/portable-realm.js` },
    licenses: Object.values(policy.sources).flatMap(source =>
      [source.license, ...(source.unicodeLicense ? [source.unicodeLicense] : [])].map(license => ({ ...license,
        path: `licenses/${posix.basename(license.path)}` }))).concat(entry.licenses),
  };
}

function describeStorageNative(node, entry) {
  const { receipt } = node.nativeBuild;
  return { package: node.name, version: node.version,
    ...receipt.artifact, ...entry.fields, path: entry.path,
    platform: receipt.platform, arch: receipt.arch, abi: receipt.abi, napi: receipt.napi,
    licenses: entry.licenses };
}

function copyScriptHostNative(copy, node, carrier) {
  const { receipt, policy, receiptHash, receiptPath } = node.nativeBuild;
  carrier.copyOutputs(copy, receipt, node);
  copy(receiptPath, `${node.path}/build/Release/script-host-native.json`, receiptHash);
  copy(receipt.sdk.path, `${node.path}/build/Release/source-sdk.js`, receipt.sdk.sha256);
  copy(receipt.portableRealm.path, `${node.path}/build/Release/portable-realm.js`, receipt.portableRealm.sha256);
  for (const source of Object.values(policy.sources)) {
    for (const license of [source.license, ...(source.unicodeLicense ? [source.unicodeLicense] : [])]) {
      copy(license.path, `licenses/${posix.basename(license.path)}`, license.sha256, undefined, true);
    }
  }
}

function copyStorageNative(copy, node, carrier) {
  const { receipt, receiptHash, receiptPath } = node.nativeBuild;
  carrier.copyOutputs(copy, receipt, node);
  copy(receiptPath, `${node.path}/build/Release/storage-native.json`, receiptHash);
}

// Each native workspace package owns its receipt, verifier and payload layout.
const NATIVE_PACKAGES = Object.freeze({
  '@meowfilm/script-host': { trust: trustedScriptHostNative, describe: describeScriptHostNative, copyOutputs: copyScriptHostNative },
  '@meowfilm/storage': { trust: trustedStorageNative, describe: describeStorageNative, copyOutputs: copyStorageNative },
});

function dependencyMap(manifest, field, location) {
  const value = manifest[field] ?? {};
  check(isObject(value), 'INVALID_DEPENDENCIES', `${location}: invalid ${field}`);
  for (const [name, range] of Object.entries(value)) {
    packageName(name);
    check(typeof range === 'string' && range.trim(), 'INVALID_DEPENDENCIES',
      `${location}: invalid dependency range for ${name}`);
  }
  return { ...value };
}

function checkManifest(manifest, locked, location, root = false) {
  check(isObject(locked) && !locked.link, 'UNLOCKED_PACKAGE', `${location}: missing lock record`);
  check(typeof manifest.name === 'string' && (locked.name === undefined || locked.name === manifest.name),
    'NAME_MISMATCH', `${location}: package name does not match lock`);
  check(manifest.version === locked.version && typeof manifest.version === 'string' && manifest.version.length > 0,
    'VERSION_MISMATCH', `${location}: installed version does not match lock`);
  for (const field of ['dependencies', 'optionalDependencies', 'peerDependencies',
    ...(root ? ['devDependencies'] : [])]) {
    const actual = dependencyMap(manifest, field, location);
    const expected = dependencyMap(locked, field, location);
    if (field === 'dependencies') {
      for (const name of Object.keys(manifest.optionalDependencies ?? {})) delete actual[name];
      for (const name of Object.keys(locked.optionalDependencies ?? {})) delete expected[name];
    }
    check(isDeepStrictEqual(actual, expected), 'DEPENDENCIES_MISMATCH',
      `${location}: installed ${field} do not match lock`);
  }
  const meta = manifest.peerDependenciesMeta ?? {};
  check(isObject(meta) && isDeepStrictEqual(meta, locked.peerDependenciesMeta ?? {}),
    'PEER_METADATA_MISMATCH', `${location}: peer metadata does not match lock`);
  for (const [name, value] of Object.entries(meta)) {
    packageName(name);
    check(isObject(value) && (value.optional === undefined || typeof value.optional === 'boolean'),
      'PEER_METADATA_MISMATCH', `${location}: invalid peer metadata for ${name}`);
  }
}

function registryMetadata(record, location) {
  let url;
  try { url = new URL(record.resolved); } catch { /* Fail with the policy error below. */ }
  check(typeof record.resolved === 'string' && !/[\s\\]/.test(record.resolved)
    && url?.origin === 'https://registry.npmjs.org' && !url.username && !url.password
    && !url.search && !url.hash && url.pathname.endsWith('.tgz'),
  'INVALID_REGISTRY', `${location}: requires a credential-free HTTPS registry.npmjs.org tarball`);
  const sizes = { sha1: 20, sha256: 32, sha384: 48, sha512: 64 };
  check(typeof record.integrity === 'string' && record.integrity.trim(),
    'MISSING_INTEGRITY', `${location}: missing registry integrity`);
  for (const token of record.integrity.trim().split(/\s+/)) {
    const match = /^(sha1|sha256|sha384|sha512)-([A-Za-z0-9+/]+={0,2})$/.exec(token);
    const bytes = match && Buffer.from(match[2], 'base64');
    check(match && bytes.length === sizes[match[1]]
      && bytes.toString('base64').replace(/=+$/, '') === match[2].replace(/=+$/, ''),
    'INVALID_INTEGRITY', `${location}: malformed registry integrity`);
  }
}

function candidates(location, name) {
  const paths = [];
  for (let dir = location; ; dir = posix.dirname(dir) === '.' ? '' : posix.dirname(dir)) {
    if (posix.basename(dir) !== 'node_modules') paths.push(posix.join(dir, 'node_modules', name));
    if (!dir) break;
  }
  return paths;
}

function fileDeclarations(root, manifest, location, workspace) {
  const required = new Set();
  function target(value, exports = false, packageMain = false) {
    if (value === null) return;
    if (packageMain && value === false) return;
    if (Array.isArray(value)) { for (const item of value) target(item, exports, packageMain); return; }
    if (isObject(value)) { for (const item of Object.values(value)) target(item, exports, packageMain); return; }
    check(typeof value === 'string' && (!exports || value.startsWith('./')),
      'UNSAFE_PATH', `${location}: invalid public file target`);
    let rel = packageMain && ['.', './'].includes(value) ? 'index' : value.replace(/^\.\//, '');
    safeRelative(rel, true);
    check(!rel.includes('%') && !rel.split('/').includes('node_modules'),
      'UNSAFE_PATH', `${location}: public file target escapes package`);
    if (!/[?*[\]{}!]/.test(rel)) {
      if (packageMain) {
        // Do not use require/import to resolve or execute dependency code.
        const choices = [rel, `${rel}.js`, `${rel}.json`, `${rel}.node`,
          `${rel}/index.js`, `${rel}/index.json`, `${rel}/index.node`];
        rel = choices.find(candidate => {
          const file = sourcePath(root, `${location}/${candidate}`, true);
          return file && lstatSync(file).isFile();
        }) ?? rel;
      }
      required.add(rel);
    }
  }
  if (manifest.exports !== undefined) target(manifest.exports, true);
  for (const field of ['main', 'module', 'types', 'typings', 'bin']) {
    if (manifest[field] !== undefined) target(manifest[field], false, field === 'main');
  }
  // npm has already selected registry tarball contents. We copy that installed
  // runtime tree, not re-run its npm-pack rules (e.g. tough-cookie's !__tests__).
  // Only workspace files rules are interpreted by this tool.
  if (workspace && manifest.files !== undefined) {
    check(Array.isArray(manifest.files), 'UNSAFE_PATH', `${location}: files must be an array`);
    for (const file of manifest.files) {
      check(typeof file === 'string' && !file.startsWith('!'), 'UNSAFE_PATH', `${location}: unsupported files pattern`);
      safeRelative(file.replace(/^\.\//, '').replace(/\/$/, ''), true);
    }
  }
  return required;
}

function buildGraph(root, product, nativeCarriers, runtimeSource) {
  const rootJSON = readJSON(root, 'package.json');
  const lockJSON = readJSON(root, 'package-lock.json');
  const manifest = rootJSON.value, lock = lockJSON.value;
  check(!sourcePath(root, 'npm-shrinkwrap.json', true), 'LOCK_CONFLICT', 'Use only the root package-lock.json');
  check([2, 3].includes(lock.lockfileVersion) && isObject(lock.packages),
    'INVALID_LOCK', 'Expected an npm v2/v3 packages lock');
  check(lock.name === manifest.name && lock.version === manifest.version,
    'ROOT_MISMATCH', 'Root package identity does not match lock');
  checkManifest(manifest, lock.packages[''], '<root>', true);
  check(isDeepStrictEqual(manifest.workspaces, lock.packages[''].workspaces),
    'WORKSPACE_MISMATCH', 'Root workspace declarations do not match lock');
  const patterns = manifest.workspaces?.packages ?? manifest.workspaces;
  check(Array.isArray(patterns) && patterns.length, 'WORKSPACE_MISMATCH', 'Missing root workspaces');
  for (const pattern of patterns) safeRelative(pattern, true);
  for (const [location, value] of Object.entries(lock.packages)) {
    if (location) safeRelative(location);
    check(isObject(value), 'INVALID_LOCK', `Invalid lock record: ${location}`);
    if (value.link) safeRelative(value.resolved);
  }
  const workspaces = discoverWorkspaces(root, manifest);
  const packages = workspaceMap(root, workspaces);
  const appRoots = new Set(), publicFiles = new Map();
  const inputs = [{ path: 'package.json', sha256: rootJSON.hash }, { path: 'package-lock.json', sha256: lockJSON.hash }];
  function recordPublicImport(exported) {
    if (!publicFiles.has(exported.name)) publicFiles.set(exported.name, new Set());
    publicFiles.get(exported.name).add(exported.target.slice(2));
  }
  const sourceFiles = runtimeSource.files.map(file => `${SHARED_SOURCE}/${file}`);
  const platform = runtimeSource.platform?.source.split('/')[1];
  const platformFiles = runtimeSource.platform?.files.map(file => `${runtimeSource.platform.source}/${file}`) ?? [];
  const runtimeFiles = new Set([...sourceFiles, ...platformFiles]);
  for (const location of runtimeFiles) {
    const code = platformFiles.includes(location) ? 'PLATFORM_IMPORT' : 'SHARED_IMPORT';
    const bytes = readFileSync(sourcePath(root, location));
    addInput(inputs, { path: location, sha256: sha256(bytes) });
    const references = sourceReferences(bytes.toString('utf8'));
    check(references.unresolvedImports.length === 0, code,
      `${location}: module specifiers must be statically resolvable`);
    for (const { specifier, kind } of references.imports) {
      if (specifier.startsWith('.')) {
        const target = posix.normalize(posix.join(posix.dirname(location), specifier));
        check(code === 'SHARED_IMPORT' ? target.startsWith(`${SHARED_SOURCE}/`)
          : runtimeOutputPath(target, platform), code,
        `${location}: relative import escapes the runtime closure: ${specifier}`);
        check(runtimeFiles.has(target), 'MISSING_SOURCE',
          `${location}: missing runtime import: ${specifier}`);
      } else if (!isBuiltin(specifier)) {
        const name = packageNameFromSpecifier(specifier);
        const workspace = name && packages.get(name);
        if (workspace) fileDeclarations(root, workspace.manifest, workspace.location, true);
        const exported = publicPackageImport(root, packages, specifier, { requireFile: false, kind });
        if (!exported && name?.startsWith('@meowfilm/')) {
          const link = lock.packages[`node_modules/${name}`];
          if (link?.link) sourcePath(root, `${link.resolved}/package.json`);
        }
        check(exported, code,
          `${location}: import is not a public workspace package: ${specifier}`);
        check(publicPackageImport(root, packages, specifier, { kind }), 'MISSING_PUBLIC_FILE',
          `${location}: public workspace target is missing: ${specifier}`);
        recordPublicImport(exported);
        appRoots.add(exported.name);
      }
    }
  }
  const workspacePaths = new Map(Object.entries(lock.packages)
    .filter(([, value]) => value.link === true)
    .map(([location, value]) => [value.resolved, location]));
  const nodes = new Map(), edges = [], omitted = [];
  function outputPath(location) {
    for (const [source, dest] of workspacePaths) {
      if (location === source || location.startsWith(`${source}/node_modules/`)) return dest + location.slice(source.length);
    }
    check(location.startsWith('node_modules/'), 'UNSUPPORTED_LAYOUT', `Unsupported installed location: ${location}`);
    return location;
  }

  function followLink(location, name) {
    const link = lock.packages[location];
    check(link?.link === true && workspacePaths.has(link.resolved),
      'PRODUCT_CLOSURE', `${location}: workspace is not enabled for ${product}`);
    check(location === `node_modules/${name}` && workspacePaths.get(link.resolved) === location,
      'UNSAFE_LINK', `${location}: unexpected workspace link`);
    const source = sourcePath(root, link.resolved);
    check(patterns.some(pattern => matchesGlob(link.resolved, pattern)),
      'WORKSPACE_MISMATCH', `${link.resolved}: not declared as a root workspace`);
    const installed = join(root, location);
    check(statOrMissing(installed)?.isSymbolicLink(), 'MISSING_WORKSPACE_LINK',
      `${location}: expected an installed workspace link`);
    sourcePath(root, posix.dirname(location));
    check(realpathSync(installed) === source, 'UNSAFE_SYMLINK', `${location}: workspace link target mismatch`);
    return link.resolved;
  }

  function moduleFiles(node, rel = '') {
    const directory = sourcePath(root, posix.join(node.location, rel));
    return readdirSync(directory, { withFileTypes: true }).flatMap(item => {
      if (item.name === 'node_modules' || OMIT_DIRECTORIES.has(item.name.toLowerCase())
          || (item.name.startsWith('.') && !LEGAL_FILE.test(item.name))) return [];
      const child = posix.join(rel, item.name);
      if (item.isDirectory()) return moduleFiles(node, child);
      return /\.(?:mjs|cjs|js)$/.test(item.name) && includedFile(child, node)
        ? [child] : [];
    });
  }
  const workspaceImports = new Map();
  function readWorkspaceImports(node) {
    const dependencies = new Set(Object.keys({
      ...node.manifest.dependencies, ...node.manifest.optionalDependencies,
      ...node.manifest.peerDependencies,
    }));
    const imported = new Set();
    workspaceImports.set(node, imported);
    for (const file of moduleFiles(node)) {
      const location = posix.join(node.location, file);
      const references = sourceReferences(readFileSync(sourcePath(root, location), 'utf8'));
      check(references.unresolvedImports.length === 0, 'PACKAGE_IMPORT',
        `${location}: module specifiers must be statically resolvable`);
      for (const { specifier, kind } of references.imports) {
        const name = packageNameFromSpecifier(specifier);
        if (!name) continue;
        if (!packages.has(name)) {
          const link = lock.packages[`node_modules/${name}`];
          if (link?.link) sourcePath(root, `${link.resolved}/package.json`);
          continue;
        }
        check(dependencies.has(name), 'PACKAGE_IMPORT',
          `${location}: undeclared workspace dependency ${name}`);
        const exported = publicPackageImport(root, packages, specifier, { requireFile: false, kind });
        check(exported, 'MISSING_PUBLIC_ENTRY',
          `${location}: workspace private import ${specifier}`);
        check(publicPackageImport(root, packages, specifier, { kind }), 'MISSING_PUBLIC_FILE',
          `${location}: workspace public target is missing: ${specifier}`);
        recordPublicImport(exported);
        imported.add(name);
      }
    }
  }

  function visit(location, expectedName) {
    const locked = lock.packages[location];
    check(locked, 'UNLOCKED_PACKAGE', `${location}: package is not locked`);
    if (locked.link) return visit(followLink(location, expectedName), expectedName);
    if (nodes.has(location)) {
      check(nodes.get(location).name === expectedName, 'NAME_MISMATCH', `${location}: package alias is not supported`);
      return nodes.get(location);
    }
    const workspace = workspacePaths.has(location);
    check(workspace || location.includes('node_modules/'), 'PRODUCT_CLOSURE', `${location}: unexpected workspace`);
    if (!workspace) registryMetadata(locked, location);
    const source = sourcePath(root, location);
    check(lstatSync(source).isDirectory(), 'INVALID_SOURCE', `${location}: expected a package directory`);
    const data = readJSON(root, `${location}/package.json`);
    const pkg = data.value;
    check(pkg.name === expectedName, 'NAME_MISMATCH', `${location}: installed package name mismatch`);
    checkManifest(pkg, locked, location);
    check(!pkg.gypfile || (workspace && pkg.gypfile === true && Object.hasOwn(NATIVE_PACKAGES, pkg.name)
      && Object.hasOwn(nativeCarriers, pkg.name)),
      'NATIVE_PAYLOAD', `${location}: native build metadata is not allowed`);
    if (pkg.name.startsWith('@meowfilm/')) {
      check(workspace, 'PRODUCT_CLOSURE', `${location}: workspace is not declared by the root manifest`);
    }
    if (workspace) {
      for (const file of ['package-lock.json', 'npm-shrinkwrap.json']) {
        check(!sourcePath(root, `${location}/${file}`, true), 'LOCK_CONFLICT', `${location}: use only the root lock`);
      }
      check(pkg.exports !== undefined, 'MISSING_PUBLIC_ENTRY', `${location}: missing workspace exports`);
    }
    const node = {
      location, path: outputPath(location), name: pkg.name, version: pkg.version,
      workspace, manifest: pkg, manifestHash: data.hash, required: fileDeclarations(root, pkg, location, workspace), locked,
      nativeBuild: pkg.gypfile ? NATIVE_PACKAGES[pkg.name].trust(root, inputs, nativeCarriers[pkg.name]) : undefined,
    };
    nodes.set(location, node); // Register before traversal: real dependency cycles are legal.
    if (workspace) readWorkspaceImports(node);
    const dependencies = dependencyMap(pkg, 'dependencies', location);
    const optional = dependencyMap(pkg, 'optionalDependencies', location);
    for (const name of Object.keys(optional)) delete dependencies[name];
    for (const [kind, entries] of [
      ['dependency', dependencies], ['optionalDependency', optional],
      ['peer', dependencyMap(pkg, 'peerDependencies', location)],
    ]) {
      for (const name of Object.keys(entries).sort()) {
        const optionalEdge = kind === 'optionalDependency' || (kind === 'peer' && pkg.peerDependenciesMeta?.[name]?.optional === true);
        let found;
        for (const candidate of candidates(location, name)) {
          const record = lock.packages[candidate];
          if (record?.link) {
            if (workspace) check(workspaceImports.get(node)?.has(name), 'PRODUCT_CLOSURE',
              `${location}: workspace dependency is not referenced by packaged source: ${name}`);
            found = visit(candidate, name);
            break;
          }
          const installed = sourcePath(root, candidate, true);
          if (!installed && !record) continue;
          check(record, 'UNLOCKED_PACKAGE', `${candidate}: installed dependency is not locked`);
          if (installed) found = visit(candidate, name);
          break; // Never fall through a missing locked nearest dependency.
        }
        if (!found) {
          check(optionalEdge, 'MISSING_DEPENDENCY', `${location}: missing required ${kind} ${name}`);
          omitted.push({ from: node.path, name, kind, range: entries[name], reason: 'not-installed' });
        }
        edges.push({ from: node, name, to: found });
      }
    }
    return node;
  }

  for (const name of appRoots) visit(`node_modules/${name}`, name);
  const destinations = new Map();
  for (const node of nodes.values()) {
    for (const file of publicFiles.get(node.name) ?? []) node.required.add(file);
    check(!destinations.has(node.path), 'PATH_COLLISION', `Duplicate package destination: ${node.path}`);
    destinations.set(node.path, node);
  }
  for (const edge of edges) {
    const resolved = candidates(edge.from.path, edge.name).find(path => destinations.has(path));
    check(destinations.get(resolved) === edge.to, 'RESOLUTION_CHANGED',
      `${edge.from.path}: relocation changes resolution of ${edge.name}`);
  }
  return { nodes: [...nodes.values()].sort((a, b) => compare(a.path, b.path)),
    omitted: omitted.sort((a, b) => compare(`${a.from}/${a.name}/${a.kind}`, `${b.from}/${b.name}/${b.kind}`)),
    inputs, runtimeSource };
}

function newOutput(root, output) {
  check(typeof output === 'string' && isAbsolute(output) && !/^(?:\\\\|\/\/)/.test(output),
    'INVALID_OUTPUT', 'Output must be a new local absolute directory');
  const tail = output.slice(parse(output).root.length).split(sep === '\\' ? /[\\/]/ : /\//);
  if (tail.at(-1) === '') tail.pop();
  check(tail.length && tail.every(part => safeSegment(part)), 'UNSAFE_PATH', 'Unsafe output path');
  output = resolve(output);
  for (const input of ['apps', 'packages', 'node_modules', '.git']) {
    check(!inside(join(root, input), output), 'OUTPUT_OVERLAP', `Output overlaps source tree: ${input}`);
  }
  let parent = dirname(output);
  for (;;) {
    const stat = statOrMissing(parent);
    check(stat?.isDirectory() && !stat.isSymbolicLink(),
      'UNSAFE_OUTPUT_PARENT', 'Output parent must exist and have no symlink ancestors');
    if (dirname(parent) === parent) break;
    parent = dirname(parent);
  }
  check(!statOrMissing(output), 'OUTPUT_EXISTS', 'Output already exists; choose a new directory');
  mkdirSync(output); // Deliberately not recursive; an existing/racing output is never adopted.
  return output;
}

function includedFile(rel, node) {
  const parts = rel.split('/');
  if (parts.some(part => LEGAL_FILE.test(part))) return true;
  if (parts.some(part => part.startsWith('.')) || /\.(?:test|spec)\.[cm]?[jt]sx?$/i.test(rel)
    || /(?:^|\/)(?:package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml)$/i.test(rel)) return false;
  if (!node.workspace || node.manifest.files === undefined || rel === 'package.json' || node.required.has(rel)) return true;
  return node.manifest.files.some(pattern => {
    pattern = pattern.replace(/^\.\//, '').replace(/\/$/, '');
    for (let path = rel; path !== '.'; path = posix.dirname(path)) {
      if (path === pattern || matchesGlob(path, pattern)) return true;
    }
    return false;
  });
}

/**
 * Offline, dependency-free packaging. Returns a manifest Promise; does not import
 * app/dependency code, install, fetch, overwrite an old output, or delete anything.
 * Synchronous file operations keep each local validation/copy step contiguous.
 */
export async function packageRuntime({ root = fileURLToPath(new URL('../../', import.meta.url)), product, output,
  profile = 'common-native', nativeCarriers, platform } = {}) {
  check(typeof product === 'string' && /^[a-z][a-z0-9-]{0,63}$(?![\s\S])/.test(product), 'INVALID_PRODUCT', 'Invalid runtime product');
  check(profile === 'common-native', 'INVALID_PROFILE', 'Only common-native is supported');
  check(typeof root === 'string' && isAbsolute(root) && !/^(?:\\\\|\/\/)/.test(root),
    'INVALID_ROOT', 'Root must be a local absolute directory');
  root = realpathSync(root);
  check(lstatSync(root).isDirectory(), 'INVALID_ROOT', 'Root must be a directory');
  check(platform || product === 'aggregate', 'INVALID_PRODUCT', 'Standalone packaging requires aggregate product');
  output = newOutput(root, output);
  const outputIdentity = lstatSync(output);
  let manifestFD;
  const files = [], occupied = new Map([[MANIFEST.toLowerCase(), { path: MANIFEST, directory: false }]]);
  const manifest = {
    schemaVersion: 1, status: 'building', product,
    entry: 'app/entry.mjs',
    assemblyProfile: profile,
    integrityScope: 'Build-input inventory only; not an upstream signature or tarball integrity verification.',
    files,
  };
  function saveManifest() {
    const bytes = Buffer.from(`${JSON.stringify(manifest, null, 2)}\n`);
    ftruncateSync(manifestFD, 0);
    for (let offset = 0; offset < bytes.length;) offset += writeSync(manifestFD, bytes, offset, bytes.length - offset, offset);
    fsyncSync(manifestFD);
  }
  let runtimeSource;
  function destination(rel) {
    safeRelative(rel);
    const rootStat = lstatSync(output);
    check(!rootStat.isSymbolicLink() && rootStat.dev === outputIdentity.dev && rootStat.ino === outputIdentity.ino,
      'UNSAFE_OUTPUT', 'Output directory identity changed');
    function reserve(path, directory) {
      const key = path.normalize('NFC').toLowerCase(), prior = occupied.get(key);
      check(!prior || (directory && prior.directory && prior.path === path),
        'PATH_COLLISION', `Case/Unicode-colliding output path: ${path}`);
      occupied.set(key, { path, directory });
    }
    let parent = output;
    let relativeParent = '';
    for (const part of rel.split('/').slice(0, -1)) {
      relativeParent = posix.join(relativeParent, part);
      reserve(relativeParent, true);
      parent = join(parent, part);
      if (!statOrMissing(parent)) mkdirSync(parent);
      const stat = lstatSync(parent);
      check(stat.isDirectory() && !stat.isSymbolicLink(), 'UNSAFE_OUTPUT', 'Output parent is not a real directory');
    }
    reserve(rel, false);
    return join(output, rel);
  }
  function copy(location, rel, expectedHash, nativeArtifact, documentation = false) {
    const file = sourcePath(root, location);
    check(!NATIVE_FILE.test(posix.basename(location))
      || (nativeArtifact?.path === location),
      'NATIVE_PAYLOAD', `Native payload is not allowed: ${location}`);
    const stat = lstatSync(file);
    check(stat.isFile(), 'INVALID_SOURCE', `Not a regular source file: ${location}`);
    const target = destination(rel);
    let inputFD, outputFD;
    manifest.incompleteFile = rel;
    try {
      inputFD = openSync(file, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
      const before = fstatSync(inputFD);
      check(before.isFile() && before.ino === stat.ino && before.dev === stat.dev,
        'SOURCE_CHANGED', `Source changed: ${location}`);
      outputFD = openSync(target, 'wx', 0o644);
      const hash = createHash('sha256'), buffer = Buffer.alloc(64 * 1024);
      let bytes = 0, count;
      while ((count = readSync(inputFD, buffer, 0, buffer.length, null)) !== 0) {
        hash.update(buffer.subarray(0, count));
        for (let offset = 0; offset < count;) offset += writeSync(outputFD, buffer, offset, count - offset);
        bytes += count;
      }
      const after = fstatSync(inputFD), digest = hash.digest('hex');
      check(before.size === after.size && before.mtimeMs === after.mtimeMs && before.ctimeMs === after.ctimeMs
        && bytes === before.size && (!expectedHash || expectedHash === digest),
      'SOURCE_CHANGED', `Source changed during packaging: ${location}`);
      check(!nativeArtifact || (bytes === nativeArtifact.bytes && digest === nativeArtifact.sha256),
        'NATIVE_HASH_MISMATCH', `Native artifact differs from its build receipt: ${location}`);
      files.push({ path: rel, bytes, sha256: digest,
        ...(documentation ? { role: 'documentation' } : {}) });
      addInput(manifest.inputs, { path: location, sha256: digest });
      delete manifest.incompleteFile;
    } finally {
      if (outputFD !== undefined) closeSync(outputFD);
      if (inputFD !== undefined) closeSync(inputFD);
    }
  }
  function copyPackage(node, rel = '') {
    const location = posix.join(node.location, rel);
    const directory = sourcePath(root, location);
    for (const item of readdirSync(directory, { withFileTypes: true }).sort((a, b) => compare(a.name, b.name))) {
      safeRelative(item.name);
      const child = posix.join(rel, item.name);
      if (item.name === 'node_modules') continue; // Only the resolved graph can add dependencies.
      check(!item.isSymbolicLink(), 'UNSAFE_SYMLINK', `Package symlink is not allowed: ${location}/${item.name}`);
      // Build intermediates and reviewed native sources are never runtime payloads.
      // Exact build outputs are copied below, through sourcePath checks.
      if (node.nativeBuild && ['build', 'native', 'binding.gyp'].includes(child)) continue;
      check(!NATIVE_FILE.test(item.name),
        'NATIVE_PAYLOAD', `Native payload is not allowed: ${location}/${item.name}`);
      if (item.isDirectory()) {
        if (OMIT_DIRECTORIES.has(item.name.toLowerCase())
          || (item.name.startsWith('.') && !LEGAL_FILE.test(item.name))) continue;
        copyPackage(node, child);
      } else if (includedFile(child, node)) {
        const documentation = !node.required.has(child) && !/\.(?:[cm]?js|json)$/i.test(child)
          && (LEGAL_FILE.test(posix.basename(child)) || DOCUMENTATION_FILE.test(posix.basename(child)));
        copy(posix.join(node.location, child), posix.join(node.path, child),
          child === 'package.json' ? node.manifestHash : undefined, undefined, documentation);
      }
    }
  }
  function copySharedRuntime() {
    for (const file of runtimeSource.files) {
      const location = `${SHARED_SOURCE}/${file}`;
      const input = readFileSync(sourcePath(root, location)), hash = sha256(input);
      copy(location, `app/${file}`, hash);
    }
  }
  try {
    manifestFD = openSync(join(output, MANIFEST), 'wx', 0o644);
    saveManifest();
    runtimeSource = discoverRuntimeSource(root, platform, product);
    const graph = buildGraph(root, product, nativeCarriers, runtimeSource);
    manifest.inputs = graph.inputs;
    manifest.omittedOptionalDependencies = graph.omitted;
    manifest.dependencies = graph.nodes.map(node => ({
      name: node.name, version: node.version, path: node.path, lockPath: node.location,
      workspace: node.workspace,
      ...(!node.workspace ? { resolved: node.locked.resolved, integrity: node.locked.integrity } : {}),
    }));
    manifest.trustedNative = graph.nodes.filter(node => node.nativeBuild).map(node =>
      NATIVE_PACKAGES[node.name].describe(node, nativeCarriers[node.name].manifestEntry(node.nativeBuild.receipt, node)));
    copySharedRuntime();
    const nativePolicy = graph.nodes.find(node => node.name === '@meowfilm/script-host')?.nativeBuild?.policy;
    const nativeLicenses = new Set(Object.values(nativePolicy?.sources ?? {}).flatMap(source => [source.license?.path, source.unicodeLicense?.path].filter(Boolean).map(path => posix.basename(path))));
    for (const name of resolveRuntimeAttributionLicenses(root, graph.nodes)) {
      if (!nativeLicenses.has(name)) copy(`LICENSES/${name}`, `licenses/${name}`, undefined, undefined, true);
    }
    addInput(manifest.inputs, { path: 'LICENSES/attribution.json', sha256: sha256(readFileSync(sourcePath(root, 'LICENSES/attribution.json'))) });
    for (const node of graph.nodes) {
      copyPackage(node);
      if (node.nativeBuild) NATIVE_PACKAGES[node.name].copyOutputs(copy, node, nativeCarriers[node.name]);
      for (const entry of node.required) {
        check(files.some(file => file.path === `${node.path}/${entry}`), 'MISSING_PUBLIC_FILE',
          `${node.location}: public file missing or excluded: ${entry}`);
      }
    }
    files.sort((a, b) => compare(a.path, b.path));
    manifest.status = 'complete';
    saveManifest();
    return manifest;
  } catch (error) {
    manifest.status = 'failed';
    manifest.error = { code: error.code ?? 'PACKAGING_FAILED', message: error.message };
    files.sort((a, b) => compare(a.path, b.path));
    if (manifestFD !== undefined) {
      try { saveManifest(); }
      catch { error.message += ' (could not persist failed status; output is not usable)'; }
    }
    throw error;
  } finally {
    if (manifestFD !== undefined) closeSync(manifestFD);
  }
}

async function main(args) {
  const options = {};
  for (let i = 0; i < args.length; i += 2) {
    check(['--product', '--output', '--profile'].includes(args[i]) && args[i + 1] && !Object.hasOwn(options, args[i].slice(2)),
      'CLI_USAGE', 'Usage: node scripts/shared/package-runtime.mjs --product aggregate --output <new absolute directory> [--profile common-native]');
    options[args[i].slice(2)] = args[i + 1];
  }
  check(options.product && options.output, 'CLI_USAGE', 'Both --product and --output are required');
  const result = await packageRuntime({ ...options, nativeCarriers: hostNativeCarriers() });
  console.log(JSON.stringify({ status: result.status, product: result.product, files: result.files.length }));
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  main(process.argv.slice(2)).catch(error => {
    console.error(`${error.code ?? 'PACKAGING_FAILED'}: ${error.message}`);
    process.exitCode = 1;
  });
}
