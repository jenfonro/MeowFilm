import { readFileSync, readdirSync, realpathSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { basename, dirname, isAbsolute, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { inside } from '../shared/build-utils.mjs';

const root = fileURLToPath(new URL('../../', import.meta.url));
const DEFAULT_PROPERTIES = Object.freeze({
  Configuration: 'Release', RuntimeIdentifier: 'win-x64', SelfContained: 'true',
  TargetLatestRuntimePatch: 'true',
});
function fail(message) { throw new Error(`Windows project boundary: ${message}`); }
function evaluateProject(project, properties) {
  return JSON.parse(execFileSync('dotnet', ['msbuild', project, '-nologo',
    '-getProperty:MSBuildProjectName,AssemblyName,UseWinUI', '-getItem:ProjectReference',
    ...Object.entries(properties).map(([name, value]) => `-p:${name}=${value}`)],
  { cwd: dirname(project), windowsHide: true, encoding: 'utf8' }));
}

// MSBuild evaluates conditional references and imports. The checker does not
// substitute a second package-version table or prohibit standard MSBuild syntax.
export function verifyWindowsProjects(directory = root, {
  evaluate = evaluateProject, properties = DEFAULT_PROPERTIES,
} = {}) {
  directory = realpathSync(directory);
  const graph = new Map(), visiting = new Set();
  const inScope = (entry, scope) => inside(resolve(directory, 'apps/windows', scope), entry.path);
  const business = entry => inScope(entry, 'app') || inScope(entry, 'src/MeowFilm.AppHost') ||
    inScope(entry, 'src/MeowFilm.Capabilities');
  const dependsOn = (entry, predicate) => entry.dependencies.some(item =>
    predicate(item) || dependsOn(item, predicate));
  function visit(path) {
    path = realpathSync(path);
    if (!inside(directory, path)) fail('project leaves repository');
    if (visiting.has(path)) fail('dependency cycle');
    if (graph.has(path)) return graph.get(path);
    visiting.add(path);
    const result = evaluate(path, properties);
    const { MSBuildProjectName: name, AssemblyName: assembly } = result.Properties;
    if (!name || !assembly) fail('missing evaluated project identity');
    const references = result.Items.ProjectReference.map(item => realpathSync(item.FullPath));
    if (new Set(references).size !== references.length) fail('duplicate project reference');
    const dependencies = references.map(visit);
    const entry = { name, assembly, path, dependencies,
      usesWinUI: result.Properties.UseWinUI?.toLowerCase() === 'true' };
    graph.set(path, entry);
    visiting.delete(path);
    return entry;
  }
  const app = visit(resolve(directory, 'apps/windows/app/MeowFilm.Windows.App.csproj'));
  for (const entry of graph.values()) {
    if (!business(entry) && dependsOn(entry, business))
      fail('shared project depends on application or business: ' + entry.name);
    const audio = inScope(entry, 'src/MeowFilm.Audio'), media = inScope(entry, 'src/MeowFilm.Media');
    if ((audio || media) && (entry.usesWinUI || dependsOn(entry, item => item.usesWinUI ||
        inScope(item, 'src/MeowFilm.Threading') ||
        inScope(item, 'src/MeowFilm.Desktop') ||
        inScope(item, 'src/MeowFilm.Capabilities') ||
        inScope(item, 'src/MeowFilm.AppHost') ||
        inScope(item, audio ? 'src/MeowFilm.Media' : 'src/MeowFilm.Audio'))))
      fail('native playback core depends beyond its neutral input boundary: ' + entry.name);
    if (inScope(entry, 'src/MeowFilm.Threading') && dependsOn(entry, item => item.usesWinUI ||
        inScope(item, 'src/MeowFilm.Audio') || inScope(item, 'src/MeowFilm.Media')))
      fail('owner threading depends beyond its neutral scheduling boundary');
  }
  const assemblies = [...graph.values()].map(item => item.assembly).sort();
  if (new Set(assemblies).size !== assemblies.length) fail('duplicate assembly identity');
  return { projects: graph.size, properties: { ...properties }, application: { name: app.assembly, dataIdentity: 'aggregate',
    projects: [...graph.values()].map(item => item.name).sort(), assemblies } };
}

export function verifyRuntimeConfiguration(config, selfContained) {
  const options = config?.runtimeOptions;
  let frameworks;
  if (selfContained) {
    if (options?.framework !== undefined || options?.frameworks !== undefined)
      fail('self-contained runtime must include its framework');
    frameworks = options?.includedFrameworks;
  } else {
    if (options?.includedFrameworks !== undefined ||
        (options?.framework !== undefined && options?.frameworks !== undefined))
      fail('framework-dependent runtime must declare one framework form');
    frameworks = options?.framework === undefined ? options?.frameworks : [options.framework];
  }
  if (!Array.isArray(frameworks) || frameworks.some(item =>
      typeof item?.name !== 'string' || !item.name.trim() ||
      typeof item?.version !== 'string' || !item.version.trim()))
    fail('runtime frameworks must declare their names and versions');
  const runtime = frameworks.find(item => item.name === 'Microsoft.NETCore.App');
  if (!runtime) fail('runtime frameworks must declare Microsoft.NETCore.App');
  return runtime.version;
}

export function verifyPublishedGraph(dataIdentity, deps, filenames, policy, publishItems = []) {
  const app = policy.application;
  if (dataIdentity !== app.dataIdentity) fail('application data identity differs');
  const declared = Object.entries(deps.libraries ?? {}).filter(([, value]) => value.type === 'project')
    .map(([name]) => name.slice(0, name.lastIndexOf('/'))).sort();
  if (declared.join() !== app.assemblies.join()) fail('published project graph differs from the evaluated graph');
  const runtimeTargetName = deps.runtimeTarget?.name;
  if (!runtimeTargetName || runtimeTargetName.split('/').at(-1) !== policy.properties.RuntimeIdentifier)
    fail('published runtime identifier differs from the evaluated graph');
  if (app.assemblies.some(name => !filenames.includes(name + '.dll')) || !filenames.includes(app.name + '.exe'))
    fail('published project assemblies are missing or unlisted');
  const target = deps.targets?.[deps.runtimeTarget?.name];
  if (!target) fail('missing runtime dependency target');
  const assets = new Set(app.assemblies.map(name => name + '.dll'));
  for (const library of Object.values(target)) {
    for (const asset of Object.keys(library.runtime ?? {})) {
      assets.add(basename(asset));
      if (!filenames.includes(basename(asset))) fail('missing managed runtime asset: ' + asset);
    }
    for (const asset of Object.keys(library.native ?? {})) {
      assets.add(basename(asset));
      if (!filenames.includes(basename(asset))) fail('missing native runtime asset: ' + asset);
    }
    for (const [asset, metadata] of Object.entries(library.runtimeTargets ?? {})) {
      if (metadata.rid !== deps.runtimeTarget.name.split('/').at(-1)) continue;
      assets.add(basename(asset));
      if (!filenames.includes(basename(asset))) fail('missing runtime target asset: ' + asset);
    }
  }
  // SDK targets publish native DLLs and WinUI resources outside .deps.json.
  for (const { RelativePath: destination } of publishItems) {
    const path = destination.replaceAll('\\', '/');
    assets.add(path);
    if (!filenames.includes(path)) fail('missing resolved publish asset: ' + path);
  }
  if (filenames.some(name => !name.includes('/') && /\.dll$/i.test(name) && !assets.has(name)))
    fail('published project assemblies are missing or unlisted');
  return { application: app.name, dataIdentity, projects: declared };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  if (!args.length) console.log(JSON.stringify(verifyWindowsProjects(), null, 2));
  else {
    const [flag, directory, identityFlag, identity, publishFlag, publishPath, ...propertyArgs] = args;
    if (args.length < 6 || flag !== '--build' || identityFlag !== '--identity' || !isAbsolute(directory)
        || publishFlag !== '--publish-items' || !isAbsolute(publishPath)
        || propertyArgs.some(arg => !/^-p:[A-Za-z_][A-Za-z0-9_]*=.+$/.test(arg)))
      fail('usage: --build <absolute output> --identity <data identity> --publish-items <absolute MSBuild JSON> [-p:Name=Value ...]');
    const properties = Object.fromEntries(propertyArgs.map(arg => {
      const index = arg.indexOf('=');
      return [arg.slice(3, index), arg.slice(index + 1)];
    }));
    if (!properties.Configuration || !properties.RuntimeIdentifier ||
        !['true', 'false'].includes(properties.SelfContained))
      fail('publish verification requires Configuration, RuntimeIdentifier and SelfContained properties');
    const policy = verifyWindowsProjects(root, { properties });
    const config = JSON.parse(readFileSync(resolve(directory, policy.application.name + '.runtimeconfig.json'), 'utf8'));
    const runtimeVersion = verifyRuntimeConfiguration(config, properties.SelfContained === 'true');
    const deps = JSON.parse(readFileSync(resolve(directory, policy.application.name + '.deps.json'), 'utf8'));
    const publishItems = JSON.parse(readFileSync(publishPath, 'utf8')).Items.ResolvedFileToPublish;
    const filenames = readdirSync(directory, { recursive: true }).map(path => path.replaceAll('\\', '/'));
    console.log(JSON.stringify({ ...verifyPublishedGraph(identity, deps, filenames, policy, publishItems),
      runtimeVersion }, null, 2));
  }
}
