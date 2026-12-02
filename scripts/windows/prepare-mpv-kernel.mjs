import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { downloadDependency } from '../shared/dependency-download.mjs';
import { cacheRoot, fileHash, sha256, treeHash, applyUnifiedPatch } from '../shared/build-utils.mjs';

export const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
export const source = join(root, 'apps/windows/native/MpvKernel');
export const cache = join(root, '.cache/windows-mpv-kernel');
export const support = join(root, 'scripts/windows/build-mpv-kernel-support.py');

async function download(item, name) {
  return downloadDependency(item, {
    directory: join(cacheRoot(), name === 'ffmpeg' ? 'ffmpeg/downloads' : 'windows-mpv-kernel/downloads'),
    suffix: '.tar.gz',
  });
}

export async function prepareMpvKernel(python) {
  const lock = JSON.parse(await readFile(join(source, 'mpv-kernel.lock.json'), 'utf8'));
  if (lock.schema !== 1 || lock.target !== 'windows-x86_64-ucrt') throw new Error('Unsupported mpv-kernel lock');
  for (const [path, hash] of Object.entries(lock.inputs))
    if (await fileHash(join(root, path)) !== hash) throw new Error(`Locked mpv-kernel input changed: ${path}`);
  const identity = sha256(JSON.stringify({ sources: lock.sources, patches: lock.patches, inputs: lock.inputs }));
  const sources = join(cache, 'sources', identity.slice(0, 16));
  const marker = join(sources, 'prepared.json');
  const archives = {};
  for (const [name, item] of Object.entries(lock.sources)) archives[name] = await download(item, name);
  if (!existsSync(marker)) {
    await mkdir(dirname(sources), { recursive: true });
    const stage = await mkdtemp(join(dirname(sources), '.preparing-'));
    try {
      for (const [name, item] of Object.entries(lock.sources)) {
        const destination = join(stage, name);
        execFileSync(python, ['-B', support, 'extract', archives[name], destination, item.treeSHA256],
          { stdio: 'inherit', windowsHide: true });
        for (const [path, hash] of Object.entries(item.licenses))
          if (await fileHash(join(destination, path)) !== hash) throw new Error(`License changed: ${name}/${path}`);
      }
      for (const patch of lock.patches) {
        const destination = join(stage, patch.source);
        const files = new Map();
        for (const [path, hashes] of Object.entries(patch.files)) {
          if (await fileHash(join(destination, path)) !== hashes.upstream) throw new Error(`Upstream file changed: ${path}`);
          files.set(path, await readFile(join(destination, path), 'utf8'));
        }
        const outputs = applyUnifiedPatch(files, await readFile(join(root, patch.path), 'utf8'));
        if (outputs.size !== files.size) throw new Error('Patch file inventory mismatch');
        for (const [path, text] of outputs) {
          if (sha256(text) !== patch.files[path].patched) throw new Error(`Patched file mismatch: ${path}`);
          await writeFile(join(destination, path), text);
        }
      }
      for (const headers of ['spirv-headers', 'vulkan-headers'])
        if (!existsSync(join(stage, headers, 'include')))
          throw new Error(`Locked ${headers} are missing`);
      const trees = {};
      for (const [name, item] of Object.entries(lock.sources)) {
        trees[name] = await treeHash(join(stage, name));
        if (trees[name] !== item.preparedTreeSHA256) throw new Error(`Prepared tree does not match lock: ${name}`);
      }
      await writeFile(join(stage, 'prepared.json'), JSON.stringify({ identity, trees }, null, 2) + '\n');
      await rename(stage, sources);
    } finally { await rm(stage, { recursive: true, force: true }); }
  }
  const prepared = JSON.parse(await readFile(marker, 'utf8'));
  if (prepared.identity !== identity) throw new Error('Invalid source preparation receipt');
  for (const [name, item] of Object.entries(lock.sources))
    if (prepared.trees[name] !== item.preparedTreeSHA256 ||
        await treeHash(join(sources, name)) !== item.preparedTreeSHA256)
      throw new Error(`Prepared source changed: ${name}`);
  return { lock, identity, prepared, sources, archives };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const locked = process.argv[2] === '--locked';
  const python = process.argv[locked ? 3 : 2];
  if (!python) throw new Error('Usage: prepare-mpv-kernel.mjs <python-executable>');
  if (locked) {
    const prepared = await prepareMpvKernel(python);
    console.log(JSON.stringify(prepared, null, 2));
  } else {
    execFileSync(python, ['-B', support, 'lock-run', join(cache, 'build.lock'), process.execPath,
      fileURLToPath(import.meta.url), '--locked', python], { stdio: 'inherit', windowsHide: true });
  }
}
