import { createHash } from 'node:crypto';
import { lstatSync, readFileSync, readdirSync } from 'node:fs';
import { readFile, readdir } from 'node:fs/promises';
import { homedir } from 'node:os';
import { isAbsolute, join, parse, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

export function assertOwnedPath(owner, target, { allowRoot = false, allowMissing = false } = {}) {
  if (!isAbsolute(owner) || !isAbsolute(target)) throw new Error('Explicit absolute development paths are required');
  const root = resolve(owner), full = resolve(target), delta = relative(root, full);
  if ((!allowRoot && !delta) || delta === '..' || delta.startsWith(`..${sep}`) || isAbsolute(delta))
    throw new Error('Development path leaves its owner');
  if (process.platform === 'win32' && (!/^[a-z]:\\/i.test(full) || full.slice(2).includes(':')))
    throw new Error('Development paths must be local and cannot use alternate data streams');
  let current = parse(full).root;
  for (const part of full.slice(current.length).split(sep).filter(Boolean)) {
    current = join(current, part);
    let info;
    try { info = lstatSync(current); }
    catch (error) {
      if (allowMissing && error.code === 'ENOENT') return full;
      throw error;
    }
    if (info.isSymbolicLink()) throw new Error('Development paths cannot traverse links or junctions');
  }
  return full;
}

// These paths are for development artifacts, never runtime application data.
export const repositoryRoot = resolve(fileURLToPath(new URL('../../', import.meta.url)));
export const tmpRoot = join(repositoryRoot, 'tmp');
assertOwnedPath(repositoryRoot, repositoryRoot, { allowRoot: true });
assertOwnedPath(repositoryRoot, tmpRoot, { allowMissing: true });

export const developerRoot = () => process.env.MEOWFILM_DEVELOPER_ROOT
  ?? (process.platform === 'win32' ? 'E:/Developer' : join(homedir(), 'Developer'));
export const cacheRoot = () => join(developerRoot(), 'cache');
export const toolsRoot = () => join(developerRoot(), 'tools');
export const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
export const fileHash = async path => sha256(await readFile(path));

export function inside(base, target) {
  const rel = relative(base, target);
  return rel === '' || (rel !== '..' && !rel.startsWith(`..${sep}`) && !isAbsolute(rel));
}

async function orderedFilePaths(directory) {
  const result = [];
  async function visit(folder) {
    for (const entry of await readdir(folder, { withFileTypes: true })) {
      const path = join(folder, entry.name);
      if (entry.isSymbolicLink()) throw new Error(`Links are not allowed in locked inputs: ${path}`);
      if (entry.isDirectory()) await visit(path);
      else if (entry.isFile()) result.push(relative(directory, path).replaceAll('\\', '/'));
      else throw new Error(`Special file in locked inputs: ${path}`);
    }
  }
  await visit(directory);
  return result.sort((a, b) => a < b ? -1 : a > b ? 1 : 0);
}

export async function fileInventory(directory) {
  const result = {};
  for (const path of await orderedFilePaths(directory)) result[path] = await fileHash(join(directory, path));
  return result;
}

export async function treeHash(directory) {
  const hash = createHash('sha256');
  for (const name of await orderedFilePaths(directory))
    hash.update(name).update('\0').update(await readFile(join(directory, name))).update('\0');
  return hash.digest('hex');
}

export function treeHashSync(directory) {
  const hash = createHash('sha256');
  const files = [];
  function visit(folder) {
    for (const entry of readdirSync(folder, { withFileTypes: true })) {
      const path = join(folder, entry.name);
      if (entry.isSymbolicLink()) throw new Error(`Links are not allowed in locked inputs: ${path}`);
      if (entry.isDirectory()) visit(path);
      else if (entry.isFile()) files.push(relative(directory, path).replaceAll('\\', '/'));
      else throw new Error(`Special file in locked inputs: ${path}`);
    }
  }
  visit(directory);
  for (const name of files.sort((a, b) => a < b ? -1 : a > b ? 1 : 0))
    hash.update(name).update('\0').update(readFileSync(join(directory, name))).update('\0');
  return hash.digest('hex');
}

// Exact, ordered unified hunks; git metadata between file blocks does not change the patch.
export function applyUnifiedPatch(files, patch) {
  const lines = patch.split('\n'), outputs = new Map();
  let index = 0;
  while (index < lines.length && lines[index]) {
    while (lines[index]?.startsWith('diff --git ') || lines[index]?.startsWith('index ')) index++;
    const old = /^--- a\/(.+)$/.exec(lines[index++]);
    const next = /^\+\+\+ b\/(.+)$/.exec(lines[index++]);
    if (!old || !next || old[1] !== next[1] || !files.has(old[1]))
      throw new Error('Invalid locked source patch');
    const path = old[1], input = files.get(path).split('\n'), output = [];
    let cursor = 0, hunks = 0;
    while (index < lines.length && lines[index].startsWith('@@')) {
      hunks++;
      const hunk = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(lines[index++]);
      if (!hunk) throw new Error('Invalid locked source patch hunk');
      const start = Number(hunk[1]) - 1;
      if (start < cursor || start > input.length) throw new Error('Out-of-order source patch');
      output.push(...input.slice(cursor, start)); cursor = start;
      let removed = 0, added = 0;
      while (index < lines.length && /^[ +\-]/.test(lines[index]) && !lines[index].startsWith('--- a/')) {
        const line = lines[index++], value = line.slice(1);
        if (line[0] !== '+') {
          if (input[cursor++] !== value) throw new Error(`Locked source context mismatch: ${path}`);
          removed++;
        }
        if (line[0] !== '-') { output.push(value); added++; }
      }
      if (removed !== Number(hunk[2] ?? 1) || added !== Number(hunk[4] ?? 1))
        throw new Error('Incomplete source patch');
    }
    if (!hunks || outputs.has(path)) throw new Error('Missing or duplicate source patch');
    output.push(...input.slice(cursor)); outputs.set(path, output.join('\n'));
  }
  if (!outputs.size || lines.slice(index).some(line => line !== ''))
    throw new Error('Empty or trailing source patch data');
  return outputs;
}
