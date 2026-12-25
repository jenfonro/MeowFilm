import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { copyFile, mkdir, readFile, readdir, rename, writeFile, rm, open } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { cacheRoot, fileHash, fileInventory, sha256, toolsRoot, treeHash } from '../shared/build-utils.mjs';
import { cache, prepareMpvKernel, root, support } from './prepare-mpv-kernel.mjs';

const native = path => path.replaceAll('\\', '/');
const json = async path => JSON.parse(await readFile(path, 'utf8'));
const save = async (path, value) => {
  await mkdir(dirname(path), { recursive: true });
  const temporary = `${path}.${process.pid}.tmp`;
  await writeFile(temporary, JSON.stringify(value, null, 2) + '\n');
  await rename(temporary, path);
};
const run = (command, args, options = {}) => execFileSync(command, args, {
  cwd: root, stdio: 'inherit', windowsHide: true, ...options,
});
const text = (command, args, options = {}) => execFileSync(command, args, {
  cwd: root, windowsHide: true, ...options, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
}).trim();
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
async function withFileLock(path, action) {
  let handle;
  try { handle = await open(path, 'wx'); return await action(); }
  finally { await handle?.close(); try { await rm(path, { force: true }); } catch {} }
}
async function atomicCopy(source, destination) { const temporary = `${destination}.${process.pid}.tmp`; await copyFile(source, temporary); await rename(temporary, destination); }


function find(...names) {
  for (const name of names) {
    if (existsSync(name)) return native(resolve(name));
    try {
      const found = text('where.exe', [name]).split(/\r?\n/)[0];
      if (found && existsSync(found)) return native(found);
    } catch { /* Check the next explicit tool path. */ }
  }
  throw new Error(`Missing mpv-kernel build tool: ${names.join(' / ')}`);
}

async function toolTree(directory, excluded = []) {
  const files = {};
  async function visit(path) {
    for (const entry of await readdir(path, { withFileTypes: true })) {
      if (entry.name === '__pycache__' || /\.(pyc|pyo)$/.test(entry.name)) continue;
      if (excluded.includes(entry.name)) continue;
      const full = join(path, entry.name);
      if (entry.isSymbolicLink()) throw new Error(`Unresolved toolchain link: ${full}`);
      if (entry.isDirectory()) await visit(full);
      else if (entry.isFile()) files[native(full.slice(directory.length + 1))] = await fileHash(full);
    }
  }
  await visit(directory);
  return Object.fromEntries(Object.entries(files).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0));
}

async function binaryInputs(tool, executables, search) {
  const files = {}, pending = [...executables];
  while (pending.length) {
    const path = native(pending.pop());
    if (files[path]) continue;
    files[path] = await fileHash(path);
    if (!/\.(exe|dll|pyd)$/i.test(path)) continue;
    const imports = text(tool.readobj, ['--coff-imports', path]);
    for (const match of imports.matchAll(/^\s+Name: ([^\r\n]+\.dll)\s*$/gmi)) {
      const local = [dirname(path), ...search].map(folder => join(folder, match[1])).find(existsSync);
      if (local) pending.push(local);
    }
  }
  return Object.fromEntries(Object.entries(files).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0));
}

async function tools(python, pkgConfig, lock) {
  const home = toolsRoot();
  const llvm = `${home}/llvm-mingw-20261104-ucrt-x86_64`;
  const bin = `${llvm}/bin`;
  const result = { python: native(python), llvm };
  for (const [key, executable] of Object.entries({
    cc: 'x86_64-w64-mingw32-clang.exe', cxx: 'x86_64-w64-mingw32-clang++.exe',
    ar: 'llvm-ar.exe', ranlib: 'llvm-ranlib.exe', nm: 'llvm-nm.exe',
    strip: 'llvm-strip.exe', windres: 'x86_64-w64-mingw32-windres.exe', readobj: 'llvm-readobj.exe',
  })) result[key] = find(`${bin}/${executable}`);
  result.cmake = find(`${home}/cmake-4.4.5-windows-x86_64/bin/cmake.exe`, 'cmake.exe');
  result.ninja = find(`${home}/ninja/ninja.exe`, 'ninja.exe');
  result.make = find(`${llvm}/bin/mingw32-make.exe`, `${home}/Strawberry/c/bin/make.exe`, 'make.exe', 'mingw32-make.exe');
  result.nasm = find(`${home}/Strawberry/c/bin/nasm.exe`, 'nasm.exe');
  result.git = find('C:/Program Files/Git/cmd/git.exe', 'git.exe');
  result.bash = find('C:/Program Files/Git/bin/bash.exe');
  result.pkgconfig = pkgConfig ? find(pkgConfig) : find(`${home}/pkgconf-3.0.11/bin/pkgconf.exe`, 'pkgconf.exe', 'pkg-config.exe');
  if (result.pkgconfig.endsWith('.pl')) throw new Error('Use native pkgconf or pkg-config.bat');
  result.pkgPerl = result.pkgconfig.endsWith('.bat') ? find(`${home}/Strawberry/perl/bin/perl.exe`, 'perl.exe') : '';
  result.perl = result.pkgPerl;
  result.meson = find(`${home}/meson-${lock.tools.meson}/meson.py`, 'meson.exe');
  result.mesonPython = result.meson.endsWith('.py');
  const mesonCommand = result.mesonPython ? result.python : result.meson;
  const mesonArgs = result.mesonPython ? ['-B', result.meson] : [];
  const versions = {
    python: text(python, ['--version']), clang: text(result.cc, ['--version']),
    cmake: text(result.cmake, ['--version']), ninja: text(result.ninja, ['--version']),
    make: text(result.make, ['--version']), nasm: text(result.nasm, ['-v']),
    meson: text(mesonCommand, [...mesonArgs, '--version']),
    perl: result.perl ? text(result.perl, ['-e', 'print $^V']) : null,
    pkgconfig: text(result.pkgPerl || result.pkgconfig,
      result.pkgPerl ? [...(result.pkgconfig.endsWith('.bat') ? ['-x'] : []), result.pkgconfig, '--version'] : ['--version']),
    node: process.version,
  };
  if (versions.meson !== lock.tools.meson) throw new Error(`Meson ${lock.tools.meson} required, found ${versions.meson}`);
  if (!versions.cmake.startsWith('cmake version 4.4.5')) throw new Error('Use prepared CMake 4.4.5');
  if (!versions.python.startsWith('Python 3.14.')) throw new Error('Use Python 3.14');
  if (!versions.nasm.includes(lock.tools.nasm)) throw new Error(`NASM ${lock.tools.nasm} required`);
  if (!versions.make.includes('GNU Make')) throw new Error('GNU make is required');
  if (!text(result.cc, ['-dumpmachine']).includes('x86_64-w64-windows-gnu') &&
      !text(result.cc, ['-dumpmachine']).includes('x86_64-w64-mingw32')) throw new Error('Not LLVM-MinGW x64');
  const installations = { [llvm]: await toolTree(llvm) };
  const installationRoots = new Set([dirname(result.make), dirname(result.nasm), dirname(result.git),
    dirname(dirname(result.git)), dirname(result.meson)]);
  for (const directory of installationRoots)
    if (existsSync(directory)) installations[native(directory)] = await toolTree(directory);
  const pythonPaths = JSON.parse(text(python, ['-B', '-c',
    'import json,sys,sysconfig; print(json.dumps([sys.base_prefix,sysconfig.get_path("stdlib")]))']));
  installations[native(pythonPaths[1])] = await toolTree(pythonPaths[1],
    ['site-packages', 'test', 'tests', 'idlelib', 'tkinter', 'turtledemo', 'ensurepip']);
  const pythonDlls = join(pythonPaths[0], 'DLLs');
  if (existsSync(pythonDlls)) installations[native(pythonDlls)] = await toolTree(pythonDlls);
  const mesonRoot = result.mesonPython ? dirname(result.meson) :
    text(python, ['-B', '-c', 'import mesonbuild,pathlib; print(pathlib.Path(mesonbuild.__file__).parent)']);
  if (!installations[native(mesonRoot)]) installations[native(mesonRoot)] = await toolTree(mesonRoot,
    ['test cases', 'test cases common', 'tests', 'docs', 'manual', '.git']);
  const gitRoot = dirname(dirname(result.git)), gitBin = join(gitRoot, 'usr/bin');
  const commands = ['bash', 'sh', 'awk', 'basename', 'cat', 'chmod', 'cmp', 'cp', 'cut', 'diff', 'dirname',
    'expr', 'find', 'grep', 'gzip', 'head', 'install', 'ln', 'ls', 'mkdir', 'mv', 'od', 'printf', 'pwd',
    'realpath', 'rm', 'sed', 'sort', 'tail', 'tee', 'touch', 'tr', 'uname', 'wc', 'xargs', 'cygpath']
    .map(name => join(gitBin, `${name}.exe`)).filter(existsSync);
  const binaries = [process.execPath, python, result.git, result.bash, result.cmake, result.ninja,
    result.make, result.nasm, result.pkgconfig, ...commands];
  if (result.perl) binaries.push(result.perl);
  if (!result.mesonPython) binaries.push(result.meson);
  for (const entry of await readdir(pythonPaths[0]))
    if (/^(python.*\.(dll|zip)|pyvenv\.cfg)$/i.test(entry)) binaries.push(join(pythonPaths[0], entry));
  installations.binaries = await binaryInputs(result, binaries,
    [gitBin, join(gitRoot, 'mingw64/bin'), dirname(python), ...(result.perl ? [dirname(result.perl)] : [])]);
  return { ...result, versions, installations };
}

function environment(tool, prefix) {
  const env = { ...process.env };
  for (const name of ['CC', 'CXX', 'AR', 'LD', 'CL', '_CL_', 'LINK', 'CFLAGS', 'CPPFLAGS', 'CXXFLAGS',
    'LDFLAGS', 'LIB', 'INCLUDE', 'LIBRARY_PATH', 'CPATH', 'CMAKE_PREFIX_PATH', 'PKG_CONFIG_PATH',
    'PKG_CONFIG_LIBDIR', 'PYTHONPATH', 'PERL5OPT', 'PERL5LIB']) delete env[name];
  env.PATH = [...new Set([`${tool.llvm}/bin`, dirname(tool.cmake), dirname(tool.ninja), dirname(tool.python),
    dirname(tool.nasm), ...(tool.perl ? [dirname(tool.perl)] : []), dirname(tool.make),
    `${dirname(dirname(tool.git))}/usr/bin`, `${dirname(dirname(tool.git))}/bin`,
    `${process.env.SystemRoot}/System32`, process.env.SystemRoot])].join(';');
  env.PYTHONDONTWRITEBYTECODE = '1';
  env.PKG_CONFIG_PATH = `${prefix}/lib/pkgconfig`;
  env.PKG_CONFIG_LIBDIR = env.PKG_CONFIG_PATH;
  env.PKG_CONFIG_SYSTEM_INCLUDE_PATH = '';
  env.PKG_CONFIG_SYSTEM_LIBRARY_PATH = '';
  for (const [key, value] of Object.entries(tool))
    if (typeof value === 'string') env[`MFK_${key.toUpperCase()}`] = value;
  return env;
}

function bashEnvironment(tool, prefix) {
  const env = environment(tool, prefix);
  env.MFK_PKG_CONFIG = tool.pkgconfig;
  env.MFK_PKG_PERL = tool.pkgPerl ?? '';
  return env;
}

const packageGroups = {
  base: ['libplacebo', 'libass', 'libunibreak', 'dav1d', 'libxml-2.0', 'zlib', 'bzip2', 'liblzma', 'shaderc', 'spirv-cross-c-shared'],
  ffmpeg: ['libavformat', 'libavcodec', 'libavutil', 'libavfilter', 'libswresample', 'libswscale'],
};

async function checkPrefix(prefix, build, kind) {
  const files = await fileInventory(prefix);
  if (Object.keys(files).some(path => /\.(dll|exe)$/i.test(path))) throw new Error('Dependencies must be static-only');
  for (const name of packageGroups[kind])
    if (!files[`lib/pkgconfig/${name}.pc`]) throw new Error(`Missing dependency package: ${name}`);
  for (const name of Object.keys(files).filter(path => path.endsWith('.pc'))) {
    const content = native(await readFile(join(prefix, name), 'utf8')).toLowerCase();
    if (content.includes(native(build).toLowerCase()) || content.includes('/.cache/windows-mpv-kernel/'))
      throw new Error(`Private build path leaked into pkg-config file: ${name}`);
  }
  return files;
}

function mesonNativeFile(tool, prefix) {
  const quote = value => `'${native(value).replaceAll("'", "\\'")}'`;
  const array = value => `[${value.map(quote).join(', ')}]`;
  return `[binaries]\nc = ${quote(tool.cc)}\ncpp = ${quote(tool.cxx)}\nar = ${quote(tool.ar)}\nstrip = ${quote(tool.strip)}\nwindres = ${quote(tool.windres)}\npkg-config = ${quote(tool.pkgconfig)}\ncmake = ${quote(tool.cmake)}\npython = ${quote(tool.python)}\nnasm = ${quote(tool.nasm)}\n\n[built-in options]\nc_args = ${array([`-I${prefix}/include`, '-D_WIN32_WINNT=0x0A00'])}\ncpp_args = ${array([`-I${prefix}/include`, '-D_WIN32_WINNT=0x0A00'])}\nc_link_args = ${array([`-L${prefix}/lib`, '-static', '-lc++', '-lc++abi', '-lunwind'])}\ncpp_link_args = ${array([`-L${prefix}/lib`, '-static', '-lc++', '-lc++abi', '-lunwind'])}\n`;
}

async function dependencyBuild(jobFile) {
  const job = await json(jobFile);
  const { prefix, build, tool, identity, inputs, kind } = job;
  const env = environment(tool, prefix);
  const receiptPath = join(dirname(prefix), 'dependency-receipt.json');
  if (existsSync(receiptPath)) {
    const receipt = await json(receiptPath);
    if (receipt.identity !== identity || !same(receipt.files, await checkPrefix(prefix, build, kind)))
      throw new Error('Dependency receipt or installed files changed');
    return;
  }
  await mkdir(prefix, { recursive: true });
  if (kind === 'ffmpeg') {
    const baseReceipt = await json(join(dirname(job.basePrefix), 'dependency-receipt.json'));
    if (baseReceipt.identity !== inputs.base || !same(baseReceipt.files, await checkPrefix(job.basePrefix, build, 'base')))
      throw new Error('Base dependency inputs changed before FFmpeg build');
    for (const [path, hash] of Object.entries(baseReceipt.files)) {
      const target = join(prefix, path);
      if (existsSync(target)) {
        if (await fileHash(target) !== hash) throw new Error(`Composed prefix changed: ${path}`);
      } else {
        await mkdir(dirname(target), { recursive: true });
        await copyFile(join(job.basePrefix, path), target);
      }
    }
  }
  const compression = join(build, 'compression-project');
  await mkdir(compression, { recursive: true });
  await copyFile(join(root, 'scripts/windows/build-mpv-kernel-compression.cmake'), join(compression, 'CMakeLists.txt'));
  await writeFile(join(build, 'native.ini'), mesonNativeFile(tool, prefix));
  const bashEnv = bashEnvironment(tool, prefix);
  for (const name of ['MFK_PKG_CONFIG', 'MFK_PKG_PERL'])
    if (bashEnv[name] !== undefined) bashEnv[`MSYS_${name}`] = bashEnv[name];
  run(tool.bash, [native(join(root, `scripts/windows/build-mpv-kernel-${kind === 'base' ? 'base' : 'deps'}.sh`)),
    job.sources, build, prefix, `${tool.llvm}/bin`, String(job.jobs), job.configuration], { env: bashEnv });
  const sourceInputs = kind === 'base' ? inputs.sources : { ffmpeg: inputs.source };
  for (const [name, item] of Object.entries(sourceInputs))
    if (await treeHash(join(job.sources, name)) !== item.preparedTreeSHA256)
      throw new Error(`Source inputs changed during dependency build: ${name}`);
  const files = await checkPrefix(prefix, build, kind);
  const command = tool.pkgPerl || tool.pkgconfig;
  const args = [...(tool.pkgPerl ? ['-x', tool.pkgconfig] : []), '--static', '--cflags', '--libs', ...packageGroups[kind]];
  await save(receiptPath, { schema: 1, identity, inputs, files,
    staticFlags: text(command, args, { env }) });
}

function inspectDll(tool, dll) {
  const output = text(tool.readobj, ['--file-headers', '--coff-imports', '--coff-exports', dll]);
  if (!output.includes('IMAGE_FILE_MACHINE_AMD64')) throw new Error('libmpv is not an x64 PE DLL');
  const imports = [...output.matchAll(/^\s+Name: ([^\r\n]+\.dll)\s*$/gmi)].map(match => match[1].toLowerCase()).sort();
  const allowed = new Set(['kernel32.dll', 'user32.dll', 'gdi32.dll', 'advapi32.dll', 'bcrypt.dll',
    'ole32.dll', 'oleaut32.dll', 'shell32.dll', 'shlwapi.dll', 'ws2_32.dll', 'winmm.dll', 'avrt.dll',
    'version.dll', 'd3d11.dll', 'dxgi.dll', 'mfplat.dll', 'mf.dll', 'mfuuid.dll', 'ucrtbase.dll',
    'ntdll.dll', 'comdlg32.dll', 'dwmapi.dll', 'imm32.dll', 'pathcch.dll', 'shcore.dll', 'uxtheme.dll',
    'secur32.dll', 'ncrypt.dll', 'crypt32.dll']);
  if (!imports.length || imports.some(name => !allowed.has(name) && !name.startsWith('api-ms-win-')))
    throw new Error(`Unexpected non-system DLL imports: ${imports.join(', ')}`);
  for (const symbol of ['mpv_create', 'mpv_initialize', 'mpv_terminate_destroy', 'mpv_render_context_create',
    'mpv_render_context_render', 'mpv_render_context_report_swap', 'mpv_render_context_free'])
    if (!output.includes(`Name: ${symbol}\n`) && !output.includes(`Name: ${symbol}\r\n`))
      throw new Error(`Missing libmpv export: ${symbol}`);
  return { imports, inspection: sha256(output) };
}

async function build(python, configuration, jobs, pkgConfig) {
  if (process.platform !== 'win32' || process.arch !== 'x64') throw new Error('MpvKernel build requires Windows x64');
  if (!['Release', 'Debug'].includes(configuration) || !Number.isInteger(jobs) || jobs < 1)
    throw new Error('Invalid MpvKernel build configuration');
  process.env.PYTHONDONTWRITEBYTECODE = '1';
  const prepared = await prepareMpvKernel(python);
  const tool = await tools(python, pkgConfig, prepared.lock);
  const recipes = {};
  for (const name of (await readdir(join(root, 'scripts/windows'))).sort())
    if (/^(prepare-mpv-kernel\.mjs|build-mpv-kernel[.-])/.test(name))
      recipes[`scripts/windows/${name}`] = await fileHash(join(root, 'scripts/windows', name));
  recipes['scripts/shared/dependency-download.mjs'] = await fileHash(join(root, 'scripts/shared/dependency-download.mjs'));
  recipes['scripts/shared/build-utils.mjs'] = await fileHash(join(root, 'scripts/shared/build-utils.mjs'));
  const commonInputs = { target: prepared.lock.target, configuration,
    configurationRecipe: sha256(mesonNativeFile.toString()), environmentRecipe: sha256(environment.toString()), tool };
  const baseInputs = { ...commonInputs,
    sources: Object.fromEntries(Object.entries(prepared.lock.sources).filter(([name]) => name !== 'ffmpeg')),
    recipes: Object.fromEntries(['scripts/windows/build-mpv-kernel-base.sh',
      'scripts/windows/build-mpv-kernel-common.sh', 'scripts/windows/build-mpv-kernel-compression.cmake']
      .map(path => [path, recipes[path]])) };
  async function ensureDependencies(kind, inputs, basePrefix) {
    const identity = sha256(JSON.stringify(inputs));
    const prefix = native(join(cacheRoot(), 'windows-mpv-kernel', identity, 'prefix'));
    const privateBuild = native(join(cache, 'dependencies', identity.slice(0, 16)));
    const jobFile = join(cache, `${kind}-dependency-job.json`);
    await save(jobFile, { kind, identity, inputs, prefix, build: privateBuild,
      sources: native(prepared.sources), jobs, configuration, tool, basePrefix });
    run(python, ['-B', support, 'lock-run', join(dirname(prefix), 'build.lock'), process.execPath,
      fileURLToPath(import.meta.url), '--dependencies', jobFile]);
    return { identity, prefix };
  }
  const base = await ensureDependencies('base', baseInputs);
  const ffmpegInputs = { ...commonInputs, base: base.identity, source: prepared.lock.sources.ffmpeg,
    recipes: Object.fromEntries(['scripts/windows/build-mpv-kernel-deps.sh',
      'scripts/windows/build-mpv-kernel-common.sh'].map(path => [path, recipes[path]])) };
  const dependencies = sha256(JSON.stringify(ffmpegInputs));
  const { prefix } = await ensureDependencies('ffmpeg', ffmpegInputs, base.prefix);
  for (const [path, hash] of Object.entries(recipes))
    if (await fileHash(join(root, path)) !== hash) throw new Error(`Build recipe changed during dependency build: ${path}`);
  for (const [path, hash] of Object.entries(prepared.lock.inputs))
    if (await fileHash(join(root, path)) !== hash) throw new Error(`Locked input changed during dependency build: ${path}`);
  const identity = sha256(JSON.stringify({ dependencies, source: prepared.lock.sources.mpv, recipes }));
  const output = join(cache, 'output'), dll = join(output, 'libmpv-2.dll');
  const managed = join(output, 'MpvKernelBuild.g.cs'), receiptPath = join(output, 'build-receipt.json');
  if (existsSync(receiptPath)) {
    const previous = await json(receiptPath);
    if (previous.identity === identity && existsSync(dll) && existsSync(managed) &&
        previous.dllSha256 === await fileHash(dll) && previous.managedSha256 === await fileHash(managed)) {
      inspectDll(tool, dll);
      console.log(`Reused MpvKernel ${identity}`);
      return;
    }
  }
  const nativeInputs = await fileInventory(join(prepared.sources, 'mpv'));
  const env = environment(tool, prefix);
  const buildDirectory = native(join(cache, 'native', identity.slice(0, 16)));
  if (!existsSync(receiptPath) && existsSync(buildDirectory)) await rm(buildDirectory, { recursive: true, force: true });
  const nativeFile = join(dirname(prefix), 'native.ini');
  await writeFile(nativeFile, mesonNativeFile(tool, prefix));
  const meson = tool.mesonPython ? [python, '-B', tool.meson] : [tool.meson];
  run(meson[0], [...meson.slice(1), 'setup', buildDirectory, native(join(prepared.sources, 'mpv')),
    `--native-file=${native(nativeFile)}`, `--prefix=${native(join(cache, 'mpv-install', identity.slice(0, 16)))}`,
    '--libdir=lib', `--buildtype=${configuration === 'Debug' ? 'debug' : 'release'}`,
    '--default-library=shared', '--wrap-mode=nodownload', '-Dprefer_static=true', '-Dauto_features=disabled',
    '-Dgpl=false', '-Dcplayer=false', '-Dlibmpv=true', '-Dd3d11=enabled', '-Dd3d-hwaccel=enabled',
    '-Dwasapi=enabled', '-Dwin32-threads=enabled', '-Dshaderc=enabled', '-Dspirv-cross=enabled', '-Dlcms2=disabled',
    '-Dvulkan=disabled', '-Dgl=disabled', '-Dtests=false', '-Dfuzzers=false', '-Dbuild-date=false',
    '-Dlibavdevice=disabled', '-Dlibbluray=disabled', '-Dlibcurl=disabled', '-Dlibarchive=disabled',
    '-Dmanpage-build=disabled', '-Dhtml-build=disabled', '-Dpdf-build=disabled'], { env });
  const config = await readFile(join(buildDirectory, 'config.h'), 'utf8');
  for (const [name, value] of Object.entries({ d3d11: 'HAVE_D3D11 1', hwaccel: 'HAVE_D3D_HWACCEL 1',
    wasapi: 'HAVE_WASAPI 1', gpl: 'HAVE_GPL 0' }))
    if (!config.includes(value)) throw new Error(`libmpv configuration omitted ${name}`);
  const targets = JSON.parse(await readFile(join(buildDirectory, 'meson-info/intro-targets.json'), 'utf8'));
  if (!targets.some(target => target.name === 'mpv' && target.type === 'shared library' &&
      target.build_by_default && target.installed && target.filename.some(path =>
        path.replaceAll('\\', '/').endsWith('/libmpv-2.dll'))))
    throw new Error('Meson configuration omitted the installed libmpv shared-library target');
  run(meson[0], [...meson.slice(1), 'compile', '-C', buildDirectory, '-j', String(jobs)], { env });
  run(meson[0], [...meson.slice(1), 'install', '-C', buildDirectory, '--no-rebuild'], { env });
  const installed = join(cache, 'mpv-install', identity.slice(0, 16));
  const candidates = [join(installed, 'lib/libmpv-2.dll'), join(installed, 'bin/libmpv-2.dll'),
    join(buildDirectory, 'libmpv-2.dll'), join(buildDirectory, 'libmpv-2.dll.p/libmpv-2.dll')];
  const built = candidates.find(existsSync);
  if (!built) throw new Error('Meson did not build the locked libmpv-2.dll output');
  const pe = inspectDll(tool, built);
  if (!same(nativeInputs, await fileInventory(join(prepared.sources, 'mpv')))) throw new Error('mpv source changed during build');
  for (const [path, hash] of Object.entries(recipes))
    if (await fileHash(join(root, path)) !== hash) throw new Error(`Build recipe changed during native build: ${path}`);
  const dllSha256 = await fileHash(built);
  const managedText = `// Generated by build-mpv-kernel.ps1; do not edit.\nnamespace MeowFilm.Media;\ninternal static class MpvKernelBuild\n{\n    internal const string Identity = "${identity}";\n}\n`;
  await mkdir(output, { recursive: true });
  await withFileLock(join(output, '.lock'), async () => {
    await atomicCopy(built, dll);
    const managedTemp = `${managed}.${process.pid}.tmp`; await writeFile(managedTemp, managedText); await rename(managedTemp, managed);
  });
  await save(receiptPath, { schema: 1, identity, dependencies, prefix, mesonBuildDirectory: buildDirectory,
    source: prepared.lock.sources.mpv, inputs: nativeInputs, recipes,
    dllSha256, managedSha256: await fileHash(managed), ...pe });
  console.log(`Built MpvKernel ${identity}\n${dll}`);
}

if (process.argv[2] === '--dependencies') await dependencyBuild(process.argv[3]);
else {
  const args = process.argv.slice(2);
  const pkgConfig = args[3]?.startsWith('--') ? '' : args[3] ?? '';
  await build(args[0], args[1] ?? 'Release', Number(args[2] ?? 1), pkgConfig);
}
