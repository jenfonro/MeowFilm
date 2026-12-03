import { createRequire } from "node:module";
import { readFileSync, realpathSync, lstatSync } from "node:fs";
import { dirname, extname, isAbsolute, relative, resolve, sep } from "node:path";
import { inside } from "../private-volume.js";
import { requireValue } from "../errors.js";
const require=createRequire(import.meta.url);
const moduleNotFound=specifier=>Object.assign(new Error(`Cannot find module '${specifier}'`),{code:"MODULE_NOT_FOUND"});
const packageNameFor=specifier=>{const parts=specifier.split("/");if(!(parts.length>=(specifier.startsWith("@")?2:1)&&parts.every(part=>part&&part!=="."&&part!=="..")&&!/[\u0000-\u001f\u007f]/.test(specifier)))throw moduleNotFound(specifier);return parts.slice(0,specifier.startsWith("@")?2:1).join("/")};
export function installModuleLoader(NodeCapabilities){NodeCapabilities.prototype.source=function(specifier,parent=null,{resolveOnly=false}={}){
    if (typeof specifier !== 'string' || (typeof parent !== 'string' && parent !== null))
      throw moduleNotFound(String(specifier));
    const base = parent === null ? null : this.sources.get(parent);
    if (parent !== null && !base) throw moduleNotFound(specifier);
    if (specifier.startsWith('/sdk/')) {
      const target = this.sources.get(specifier);
      if (!base || !target || target.packageRoot !== base.packageRoot ||
        !inside(base.packageRoot, target.file)) throw moduleNotFound(specifier);
      const json = extname(target.file) === '.json';
      return resolveOnly ? { id: specifier, json }
        : { id: specifier, source: readFileSync(target.file, 'utf8'), json };
    }
    if (specifier.startsWith('/') || specifier.includes('\\')) throw moduleNotFound(specifier);
    const bare = !specifier.startsWith('.');
    if (!bare && !base) throw moduleNotFound(specifier);
    const packageName = bare ? packageNameFor(specifier) : null;
    if (bare && packageName.startsWith('@meowfilm/')) throw moduleNotFound(specifier);

    let file;
    if (bare) {
      try { file = require.resolve(specifier, base ? { paths: [dirname(base.file)] } : undefined); }
      catch { throw moduleNotFound(specifier); }
    } else {
      const filename = resolve(dirname(base.file), specifier);
      const candidates = [filename, filename + '.js', filename + '.cjs', filename + '.json',
        resolve(filename, 'index.js'), resolve(filename, 'index.cjs'), resolve(filename, 'index.json')];
      file = candidates.find(candidate => {
        try {
          const info = lstatSync(candidate);
          return info.isFile() || info.isSymbolicLink();
        } catch (error) {
          if (error?.code !== 'ENOENT' && error?.code !== 'ENOTDIR') throw error;
          return false;
        }
      });
      if (!file) throw moduleNotFound(specifier);
    }
    if (!isAbsolute(file)) throw moduleNotFound(specifier);
    requireValue(!lstatSync(file).isSymbolicLink(), 'PERMISSION_DENIED');
    file = realpathSync(file);

    let current = dirname(file), packageRoot = null, manifest = null, nearestType;
    for (;;) {
      let candidate;
      try { candidate = JSON.parse(readFileSync(current + '/package.json', 'utf8')); }
      catch (error) {
        if (error?.code !== 'ENOENT') throw error;
        const next = dirname(current);
        if (next === current) throw moduleNotFound(specifier);
        current = next;
        continue;
      }
      if (nearestType === undefined && Object.hasOwn(candidate, 'type'))
        nearestType = candidate.type;
      if (typeof candidate?.name === 'string' && candidate.name.length > 0) {
        manifest = candidate;
        packageRoot = current;
        break;
      }
      const next = dirname(current);
      if (next === current) throw moduleNotFound(specifier);
      current = next;
    }
    if ((bare && manifest.name !== packageName) || manifest.name.startsWith('@meowfilm/') ||
      !packageRoot.split(sep).includes('node_modules')) throw moduleNotFound(specifier);

    const insidePackage = filename => inside(packageRoot, filename);
    const resolveConditionalTarget = value => {
      if (typeof value === 'string') {
        if (/\.mjs$/i.test(value) || /\.d\.(?:ts|cts)$/i.test(value)) return null;
        return value;
      }
      if (Array.isArray(value)) {
        for (const entry of value) {
          const resolved = resolveConditionalTarget(entry);
          if (resolved !== null) return resolved;
        }
        return null;
      }
      if (!value || typeof value !== 'object') return null;
      for (const [key, entry] of Object.entries(value)) {
        if (['node', 'require', 'default'].includes(key)) {
          const resolved = resolveConditionalTarget(entry);
          if (resolved !== null) return resolved;
        }
      }
      return null;
    };
    const resolveExports = (exportsValue, subpath) => {
      if (exportsValue && typeof exportsValue === 'object' && !Array.isArray(exportsValue)) {
        const keys = Object.keys(exportsValue);
        if (keys.some(key => key.startsWith('.'))) {
          if (Object.hasOwn(exportsValue, subpath)) return resolveConditionalTarget(exportsValue[subpath]);
          for (const key of keys.filter(key => key.includes('*'))) {
            const [prefix, suffix] = key.split('*');
            if (!subpath.startsWith(prefix) || !subpath.endsWith(suffix)) continue;
            const capture = subpath.slice(prefix.length, subpath.length - suffix.length);
            const substitute = value => {
              if (typeof value === 'string') return value.replaceAll('*', capture);
              if (Array.isArray(value)) return value.map(substitute);
              if (value && typeof value === 'object')
                return Object.fromEntries(Object.entries(value).map(([name, entry]) => [name, substitute(entry)]));
              return value;
            };
            return resolveConditionalTarget(substitute(exportsValue[key]));
          }
          return null;
        }
      }
      return subpath === '.' ? resolveConditionalTarget(exportsValue) : null;
    };
    const isESM = extname(file) === '.mjs' ||
      extname(file) === '.js' && (nearestType ?? manifest.type) === 'module';
    if (isESM) {
      const subpath = bare ? (specifier === packageName ? '.' : '.' + specifier.slice(packageName.length)) : null;
      const target = subpath === null ? null : resolveExports(manifest.exports, subpath);
      let fallback = target === null ? null : resolve(packageRoot, target);
      if (fallback === null && specifier === packageName &&
        typeof manifest.main === 'string' && manifest.main.length > 0) {
        const declared = resolve(packageRoot, manifest.main);
        const candidates = extname(declared) ? [declared] : [declared, declared + '.cjs', declared + '.js',
          resolve(declared, 'index.cjs'), resolve(declared, 'index.js')];
        fallback = candidates.find(candidate => {
          try { return lstatSync(candidate).isFile() || lstatSync(candidate).isSymbolicLink(); }
          catch { return false; }
        }) ?? null;
      }
      if (fallback !== null) {
        if (!insidePackage(fallback)) throw moduleNotFound(specifier);
        requireValue(!lstatSync(fallback).isSymbolicLink(), 'PERMISSION_DENIED');
        file = realpathSync(fallback);
      }
    }
    if (!['.js', '.cjs', '.json'].includes(extname(file))) throw moduleNotFound(specifier);
    requireValue(insidePackage(file), 'PERMISSION_DENIED');
    if (!bare && base) requireValue(inside(base.packageRoot, file), 'PERMISSION_DENIED');

    const id = '/sdk/' + manifest.name + '/' + relative(packageRoot, file).split(sep).join('/');
    this.sources.set(id, { file, packageRoot, packageName: manifest.name });
    if (resolveOnly) return { id, json: extname(file) === '.json' };
    return { id, source: readFileSync(file, 'utf8'), json: extname(file) === '.json' };
  }

};
