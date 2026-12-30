import { build } from 'esbuild';
import { createHash } from 'node:crypto';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { dirname, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = fileURLToPath(new URL('../../', import.meta.url));
const sourceDirectory = resolve(root, 'packages/script-host/src');
const outputDirectory = resolve(root, 'packages/script-host/build/Release');

export async function buildPortableRealm({ directory = outputDirectory } = {}) {
  const captured = new Map();
  const readInput = async path => {
    const bytes = await readFile(resolve(root, path));
    captured.set(resolve(root, path), createHash('sha256').update(bytes).digest('hex'));
    return bytes;
  };
  // The bundler input inventory includes this build script itself. Capture it
  // through the same read path so the post-build integrity check has a real
  // digest rather than an absent entry.
  await readInput(fileURLToPath(import.meta.url));
  const result = await build({
    absWorkingDir: root,
    entryPoints: [resolve(sourceDirectory, 'portable-realm/index.js')],
    bundle: true, platform: 'neutral', format: 'iife', globalName: '__portableRealm', target: 'es2023', write: false, metafile: true,
    plugins: [{ name: 'portable-node-free', setup(plugin) {
      plugin.onResolve({ filter: /^node:/ }, input => { throw new Error(`Node dependency in portable realm: ${input.path}`); });
      plugin.onLoad({ filter: /.*/, namespace: 'file' }, async input => ({
        contents: await readInput(input.path), loader: 'js', resolveDir: dirname(input.path),
      }));
    } }],
  });
  const outputText = `(() => {\n${result.outputFiles[0].text}\nreturn __portableRealm.runtime;\n})()`;
  const outputPath = resolve(directory, 'portable-realm.js');
  const toRelative = path => {
    const value = relative(root, resolve(root, path)).split(sep).join('/');
    if (value.startsWith('../')) throw new Error('Portable realm input outside the workspace');
    return value;
  };
  const paths = [...new Set([...Object.keys(result.metafile.inputs), fileURLToPath(import.meta.url)].map(toRelative))].sort();
  const inputs = await Promise.all(paths.map(async path => {
    const sha256 = captured.get(resolve(root, path));
    const current = createHash('sha256').update(await readFile(resolve(root, path))).digest('hex');
    if (!sha256 || sha256 !== current) throw new Error(`Portable realm input changed during build: ${path}`);
    return { path, sha256 };
  }));
  await mkdir(directory, { recursive: true });
  await writeFile(outputPath, outputText);
  return { path: toRelative(outputPath), bytes: Buffer.byteLength(outputText), sha256: createHash('sha256').update(outputText).digest('hex'), inputs };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const result = await buildPortableRealm();
  console.log(result.path);
}
