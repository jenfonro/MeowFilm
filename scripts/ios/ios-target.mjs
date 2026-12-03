import { readFileSync } from 'node:fs';
import { iosTargetPolicy } from '../quickjs/native-inputs.mjs';

const nativePolicy = JSON.parse(readFileSync(new URL('../script-host-native.json', import.meta.url), 'utf8'));

// One target identity is shared by the builder, offline packager and loader.
export function iosTarget(sdk, arch, minimumOS = nativePolicy.ios.minimumOS) {
  const target = iosTargetPolicy(nativePolicy, sdk, arch);
  if (!['iphoneos', 'iphonesimulator'].includes(sdk)
      || !target || target.platform !== 'ios'
      || target.variant !== (sdk === 'iphonesimulator' ? 'simulator' : null)
      || minimumOS !== nativePolicy.ios.minimumOS) {
    throw Object.assign(new Error('Unsupported iOS native target'), { code: 'NATIVE_TARGET_MISMATCH' });
  }
  return { ...target, minimumOS };
}

export function iosArtifacts(target) {
  const selected = iosTarget(target.sdk, target.arch, target.minimumOS);
  const directory = `.cache/ios-native/${selected.sdk}-${selected.xcframeworkArchitecture}`;
  return {
    directory,
    scriptHost: {
      framework: `${directory}/MeowScriptHost.framework`,
      artifact: `${directory}/MeowScriptHost.framework/MeowScriptHost`,
      info: `${directory}/MeowScriptHost.framework/Info.plist`,
      receipt: `${directory}/build/Release/script-host-native.json`,
      sdk: `${directory}/build/Release/source-sdk.js`,
      portableRealm: `${directory}/build/Release/portable-realm.js`,
      catWebValues: `${directory}/build/Release/cat-web-values.cjs`,
      exports: `${directory}/exports.json`,
    },
    storage: {
      directory: `${directory}/storage`,
      framework: `${directory}/MeowStorageNative.framework`,
      artifact: `${directory}/MeowStorageNative.framework/MeowStorageNative`,
      info: `${directory}/MeowStorageNative.framework/Info.plist`,
      receipt: `${directory}/storage/build/Release/storage-native.json`,
      exports: `${directory}/storage/exports.json`,
    },
  };
}

export const IOS_CARRIERS = Object.freeze({
  scriptHost: { name: 'MeowScriptHost', identifier: 'dev.meowfilm.script-host', links: [] },
  storage: { name: 'MeowStorageNative', identifier: 'dev.meowfilm.storage-native',
    links: ['@rpath/MeowSQLite.framework/MeowSQLite'] },
});

// The constructor adapter is version-specific; its dependency graph comes from the entry.
export const IOS_CAT_WEB_VALUES = Object.freeze({
  version: '6.29.1',
  license: { path: 'node_modules/undici/LICENSE',
    sha256: 'a6db8096b2707bc0102d256917d4d33f298ba36d8c3f25de067a2b5bb379db27' },
});

export function checkIOSMachO(bytes, target, carrier) {
  const fail = () => { throw Object.assign(new Error('iOS Mach-O target mismatch'), { code: 'NATIVE_TARGET_MISMATCH' }); };
  const selected = iosTarget(target.sdk, target.arch, target.minimumOS);
  const [major, minor] = selected.minimumOS.split('.').map(Number);
  const minimum = (major << 16) | (minor << 8);
  if (bytes.length < 32 || bytes.readUInt32LE(0) !== 0xfeedfacf
      || bytes.readUInt32LE(4) !== { x86_64: 0x01000007, arm64: 0x0100000c }[selected.xcframeworkArchitecture]
      || bytes.readUInt32LE(12) !== 6) fail(); // MH_DYLIB, never a host .node bundle.
  const count = bytes.readUInt32LE(16), end = 32 + bytes.readUInt32LE(20);
  if (end > bytes.length) fail();
  let offset = 32, builds = 0;
  const dylibs = [];
  for (let index = 0; index < count; index++) {
    if (offset + 8 > end) fail();
    const command = bytes.readUInt32LE(offset), size = bytes.readUInt32LE(offset + 4);
    if (size < 8 || offset + size > end) fail();
    if (command === 0x32) { // LC_BUILD_VERSION
      if (size < 24 || bytes.readUInt32LE(offset + 8) !== (selected.variant === 'simulator' ? 7 : 2)
          || bytes.readUInt32LE(offset + 12) !== minimum) fail();
      builds++;
    }
    if ([0xc, 0x80000018, 0x8000001f, 0x80000023].includes(command)) {
      if (size < 24) fail();
      const start = offset + bytes.readUInt32LE(offset + 8);
      const stop = bytes.indexOf(0, start);
      if (start < offset + 24 || stop < start || stop >= offset + size) fail();
      dylibs.push(bytes.toString('utf8', start, stop));
    }
    offset += size;
  }
  if (offset !== end || builds !== 1
      || !dylibs.includes('@rpath/NodeMobile.framework/NodeMobile')
      || !carrier.links.every(name => dylibs.includes(name))
      || dylibs.some(name => ![
        '@rpath/NodeMobile.framework/NodeMobile', '/usr/lib/libc++.1.dylib',
        '/usr/lib/libSystem.B.dylib',
        ...carrier.links,
      ].includes(name))) fail();
  return { dylibs };
}

export function checkIOSSymbols(exported, undefinedSymbols, expected) {
  const fail = () => { throw Object.assign(new Error('iOS native symbol boundary mismatch'), { code: 'NATIVE_TARGET_MISMATCH' }); };
  if (!Array.isArray(exported) || JSON.stringify([...exported].sort()) !== JSON.stringify([...expected].sort())
      || typeof undefinedSymbols !== 'string') fail();
  const lines = undefinedSymbols.split(/\r?\n/);
  const nodeImports = lines.filter(line => /\(from NodeMobile(?:\)|[/.])/.test(line));
  if (!nodeImports.length || nodeImports.some(line => !/\bexternal _(?:napi_|node_api_)/.test(line))
      || lines.some(line => /_(?:JS_|js_|EVP_|OSSL_|OPENSSL_|zlibVersion|inflate|deflate|z_)/.test(line))) fail();
}

export function frameworkInfoPlist(carrier, target) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>${carrier.identifier}</string>
<key>CFBundleExecutable</key><string>${carrier.name}</string>
<key>CFBundleName</key><string>${carrier.name}</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>${target.minimumOS}</string>
<key>CFBundleSupportedPlatforms</key><array><string>${target.sdk === 'iphoneos' ? 'iPhoneOS' : 'iPhoneSimulator'}</string></array>
</dict></plist>
`;
}

export function bindingIdentityHeader(bindingIdentity, target) {
  return [
    `#define MEOW_BINDING_IDENTITY "${bindingIdentity}"`,
    `#define MEOW_TARGET_SDK "${target.sdk}"`,
    `#define MEOW_TARGET_ARCH "${target.arch}"`,
    `#define MEOW_MINIMUM_OS "${target.minimumOS}"`, '',
  ].join('\n');
}

export function iosIdentity(base, extra) {
  return {
    schemaVersion: base.schemaVersion, abi: base.abi, napi: base.napi,
    platform: base.platform, target: base.target, ...extra,
    inputs: base.inputs, nodeMobile: base.nodeMobile,
    nodeHeaderFiles: base.nodeHeaderFiles, toolchain: base.toolchain,
  };
}
