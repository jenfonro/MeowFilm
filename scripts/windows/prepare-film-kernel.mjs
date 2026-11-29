import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { cp, mkdir, mkdtemp, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { downloadDependency } from '../shared/dependency-download.mjs';
import { cacheRoot, sha256, fileHash, treeHash, applyUnifiedPatch } from '../shared/build-utils.mjs';

export const root = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
export const source = join(root, 'apps/windows/native/FilmKernel');
export const cache = join(root, '.cache/windows-film-kernel');
export const support = join(root, 'scripts/windows/build-film-kernel-support.py');
async function download(item, name) {
  return downloadDependency(item, {
    directory: join(cacheRoot(), name === 'ffmpeg' ? 'ffmpeg/downloads' : 'windows-film-kernel/downloads'),
    suffix: '.tar.gz',
  });
}

export async function prepareFilmKernel(python) {
  const lock = JSON.parse(await readFile(join(source, 'film-kernel.lock.json'), 'utf8'));
  if (lock.schema !== 1 || lock.target !== 'windows-x86_64-ucrt') throw new Error('Unsupported film-kernel lock');
  for (const [path, hash] of Object.entries(lock.inputs))
    if (await fileHash(join(root, path)) !== hash) throw new Error(`Locked patch/header/wrap changed: ${path}`);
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
      const header = await readFile(join(source, 'ffmpeg-private.h'));
      for (const folder of ['libavformat', 'libavutil'])
        await writeFile(join(stage, 'ffmpeg', folder, 'meowfilm-private.h'), header);
      for (const name of ['jinja', 'markupsafe', 'fast_float'])
        await cp(join(stage, name), join(stage, 'placebo/3rdparty', name), { recursive: true });
      const trees = {};
      for (const [name, item] of Object.entries(lock.sources)) {
        trees[name] = await treeHash(join(stage, name));
        if (trees[name] !== item.preparedTreeSHA256) throw new Error(`Prepared tree does not match lock: ${name}`);
      }
      await writeFile(join(stage, 'prepared.json'), JSON.stringify({ identity, trees }, null, 2) + '\n');
      // The caller holds the workspace OS lock; never overwrite existing prepared sources.
      await rename(stage, sources);
    } finally { await rm(stage, { recursive: true, force: true }); }
  }
  const prepared = JSON.parse(await readFile(marker, 'utf8'));
  if (prepared.identity !== identity) throw new Error('Invalid source preparation receipt');
  for (const name of Object.keys(lock.sources))
    if (prepared.trees[name] !== lock.sources[name].preparedTreeSHA256 ||
        await treeHash(join(sources, name)) !== lock.sources[name].preparedTreeSHA256)
      throw new Error(`Prepared source changed: ${name}`);
  return { lock, identity, prepared, sources, archives };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv[2] === '--locked') {
    const result = await prepareFilmKernel(process.argv[3]);
    console.log(JSON.stringify(result, null, 2));
  } else {
    const python = process.argv[2];
    if (!python) throw new Error('Usage: node prepare-film-kernel.mjs <python-executable>');
    execFileSync(python, ['-B', support, 'lock-run', join(cache, 'build.lock'),
      process.execPath, fileURLToPath(import.meta.url), '--locked', python],
    { stdio: 'inherit', windowsHide: true });
  }
}
