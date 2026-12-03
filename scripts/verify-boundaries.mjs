import { existsSync, lstatSync, readdirSync, readFileSync } from 'node:fs';
import { isBuiltin } from 'node:module';
import { dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';
import { repositoryRoot, inside } from './shared/build-utils.mjs';
import { discoverWorkspaces } from './shared/verify-dependency-lock.mjs';
import {
  packageNameFromSpecifier, publicPackageImport, sourceReferences, workspaceMap,
} from './shared/module-policy.mjs';
import { verifyLicenseInventory } from './shared/license-closure.mjs';

const portablePackage = '@meowfilm/source-runtime';

export function verifyBoundaries(root = repositoryRoot) {
  verifyLicenseInventory(root);
  const workspaces = discoverWorkspaces(root, JSON.parse(readFileSync(join(root, 'package.json'), 'utf8')));
  const names = new Set([...workspaces.values()].map(manifest => manifest.name));
  const packages = workspaceMap(root, workspaces);
  const graph = new Map(), errors = [];
  function walk(directory) {
    return readdirSync(directory, { withFileTypes: true }).flatMap(entry => {
      if (['node_modules', 'dist', '.build', 'build', '.npm-cache', '.cache'].includes(entry.name)) return [];
      const path = join(directory, entry.name);
      if (entry.isSymbolicLink()) { errors.push(`${relative(root, path)}: linked source`); return []; }
      return entry.isDirectory() ? walk(path) : [path];
    });
  }
  for (const [location, manifest] of workspaces) {
    const base = join(root, location);
    const dependencies = new Set(Object.keys({ ...manifest.dependencies, ...manifest.optionalDependencies,
      ...manifest.peerDependencies, ...manifest.devDependencies }));
    graph.set(manifest.name, [...dependencies].filter(name => names.has(name)));
    for (const file of walk(base).filter(path => /\.[cm]?js$/.test(path))) {
      const references = sourceReferences(readFileSync(file, 'utf8'));
      if (references.unresolvedImports.length) {
        errors.push(`${relative(root, file)}: module specifiers must be statically resolvable`);
      }
      for (const { specifier: target, kind } of references.imports) {
        if (manifest.name === portablePackage && (isBuiltin(target) || target.startsWith('node:'))) {
          errors.push(`${relative(root, file)}: portable runtime imports Node builtin ${target}`);
        }
        if (target.startsWith('.')) {
          const path = relative(base, resolve(dirname(file), target));
          if (path === '..' || path.startsWith('..' + sep) || isAbsolute(path))
            errors.push(`${relative(root, file)}: escapes package boundary: ${target}`);
        } else {
          const name = packageNameFromSpecifier(target);
          if (names.has(name) && name !== manifest.name) {
            if (!dependencies.has(name)) errors.push(`${relative(root, file)}: undeclared workspace dependency ${name}`);
            else if (!publicPackageImport(root, packages, target, { kind }))
              errors.push(`${relative(root, file)}: workspace private import ${target}`);
          }
        }
      }
      if (manifest.name === portablePackage) {
        for (const name of references.globals) {
          errors.push(`${relative(root, file)}: portable runtime uses host global ${name}`);
        }
      }
    }
  }
  const shared = join(root, 'apps/runtime');
  const runtimes = [{ directory: shared, shared: true }];
  for (const entry of readdirSync(join(root, 'apps'), { withFileTypes: true })) {
    if (entry.name === 'runtime') continue;
    const directory = join(root, 'apps', entry.name, 'runtime');
    if (entry.isDirectory() && existsSync(directory)) runtimes.push({ directory, shared: false });
  }
  for (const runtime of runtimes) {
    if (!existsSync(runtime.directory)) continue;
    if (lstatSync(runtime.directory).isSymbolicLink()) {
      errors.push(`${relative(root, runtime.directory)}: linked source`);
      continue;
    }
    for (const file of walk(runtime.directory).filter(path => /\.[cm]?js$/.test(path))) {
      const references = sourceReferences(readFileSync(file, 'utf8'));
      if (references.unresolvedImports.length) {
        errors.push(`${relative(root, file)}: module specifiers must be statically resolvable`);
      }
      for (const { specifier: target, kind } of references.imports) {
        if (target.startsWith('.')) {
          const path = resolve(dirname(file), target);
          if (!inside(runtime.directory, path) && (runtime.shared || !inside(shared, path)))
            errors.push(`${relative(root, file)}: escapes runtime source boundary: ${target}`);
          if (!existsSync(path) || !lstatSync(path).isFile() || lstatSync(path).isSymbolicLink())
            errors.push(`${relative(root, file)}: missing/non-regular relative import: ${target}`);
        } else if (!isBuiltin(target) && !publicPackageImport(root, packages, target, { kind })) {
          errors.push(`${relative(root, file)}: runtime private/undeclared import: ${target}`);
        }
      }
    }
  }
  function visit(name, path) {
    if (path.includes(name)) { errors.push('Dependency cycle: ' + [...path, name].join(' -> ')); return; }
    for (const dependency of graph.get(name) ?? []) visit(dependency, [...path, name]);
  }
  for (const name of graph.keys()) visit(name, []);
  assert.equal(errors.length, 0, errors.join('\n'));
  return { packages: workspaces.size };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  console.log(`Boundary checks passed for ${verifyBoundaries().packages} declared packages.`);
}
