import { randomUUID, createHash } from 'node:crypto';
import { mkdir, readFile, readdir, stat, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises';
import { basename, dirname, isAbsolute, join, relative, sep } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { classifySourceFailure, sourceDiagnosticObservers } from './source-acceptance-diagnostics.mjs';
import {
  classifyJsonResponseBody, createReportWriter, loadAcceptanceHttp, preparePayloadRuntime, probeMedia,
} from './accept-common.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const defaultOutput = join(root, 'tmp/test-results/script-sources/acceptance.json');
const args = process.argv.slice(2), options = {};
for (let i = 0; i < args.length; i++) {
  const arg = args[i];
  if (arg === '--live') { options.live = true; continue; }
  if (arg === '--probe-media') { options.probeMedia = true; continue; }
  if (arg === '--discover-only') { options.discoverOnly = true; continue; }
  if (!['--kind', '--scripts', '--records', '--payload', '--output', '--protocol', '--site', '--actions', '--url'].includes(arg) || !args[i + 1]) throw new Error('Invalid acceptance arguments');
  options[arg.slice(2)] = args[++i];
}
options.kind ??= 'lx';
if (!['lx', 'cat', 'source'].includes(options.kind)) throw new Error('Acceptance kind must be lx, cat or source');
if (options.kind === 'source') {
  if (options.site || options.actions || options.discoverOnly || options.url) throw new Error('Source acceptance does not accept --site, --actions, --discover-only or --url');
  await import('./accept-reader-sources.mjs');
} else {
  if (options.url && options.scripts) throw new Error('--url and --scripts are mutually exclusive');
  if (!options.url && !options.scripts) throw new Error('Specify --scripts or --url');
  if (options.url) { const parsed = new URL(options.url); if (!['http:', 'https:'].includes(parsed.protocol)) throw new Error('--url must use http or https'); }
  if (options.protocol !== undefined) throw new Error('--protocol requires --kind source');
  if (options.kind === 'cat' && !options.live) throw new Error('Cat acceptance requires --live');
  if (options.probeMedia && !options.live) throw new Error('Media probing requires --live');
  const output = options.output ?? defaultOutput;
  if (!isAbsolute(output)) throw new Error('Acceptance output must be absolute');
  const outputDelta = relative(join(root, 'tmp'), output);
  if (outputDelta === '..' || outputDelta.startsWith('..' + sep) || isAbsolute(outputDelta)) throw new Error('Acceptance output must stay in repository tmp');
  const moduleFile = options.kind === 'cat' ? 'cat-script.mjs' : 'music-script.mjs';
  let modulePath = join(root, 'apps/runtime/modules', moduleFile);
  let hook;
  if (options.payload) {
    const entry = `app/modules/${moduleFile}`;
    const required = [entry, ...(options.kind === 'cat' ? ['app/modules/cat-probe.mjs'] : []),
      'app/bootstrap.mjs', 'app/contracts.mjs',
      'app/modules/source-candidates.mjs', 'node_modules/@meowfilm/runtime-bridge/src/index.js',
      'node_modules/@meowfilm/script-host/src/index.js',
      'node_modules/@meowfilm/storage/src/engine/database.js',
      'node_modules/@meowfilm/storage/src/native-storage.js'];
    const prepared = await preparePayloadRuntime(options.payload, required);
    modulePath = join(prepared.payloadRoot, entry);
    hook = prepared.hook;
  }
  let runtimeModule, records, directory, files;
  let remoteTemp;
  try {
    if (options.url) {
      const tempRoot = join(root, 'tmp/test-results/script-sources'); await mkdir(tempRoot, { recursive: true });
      remoteTemp = await mkdtemp(join(tempRoot, 'remote-'));
      const response = await fetch(options.url); if (!response.ok) throw new Error(`Remote source download failed: ${response.status}`);
      const bytes = Buffer.from(await response.arrayBuffer()); const filename = `remote-${createHash('sha256').update(bytes).digest('hex').slice(0, 12)}.js`;
      await writeFile(join(remoteTemp, filename), bytes); options.scripts = join(remoteTemp, filename); options.remoteName = filename;
    }
    runtimeModule = await import(pathToFileURL(modulePath).href);
    records = options.records ? JSON.parse(await readFile(options.records, 'utf8')) : {};
    const sourcePath = await realpath(options.scripts);
    const singleFile = (await stat(sourcePath)).isFile();
    directory = singleFile ? dirname(sourcePath) : sourcePath;
    files = singleFile ? [options.remoteName ?? basename(sourcePath)].filter(file => file.endsWith('.js'))
      : (await readdir(directory, { withFileTypes: true }))
        .filter(file => file.isFile() && file.name.endsWith('.js')).map(file => file.name).sort();
    if (!files.length) throw new Error('No JS sources to accept');
  } catch (error) {
    hook?.deregister();
    if (remoteTemp) await rm(remoteTemp, { recursive: true, force: true });
    throw error;
  }
  const createMusicScriptModule = runtimeModule.createMusicScriptModule;
  const createCatScriptModule = runtimeModule.createCatScriptModule;

  const runtimeDirectory = dirname(dirname(modulePath));
  const openAcceptanceHttp = await loadAcceptanceHttp(runtimeDirectory, Boolean(options.payload));
  const openHttp = module => openAcceptanceHttp(module, { useAssemble: true });
  const report = { kind: options.kind, mode: options.discoverOnly && options.live ? 'live-discover-only' : options.live ? 'live' : 'offline-init', modulePath, rows: [] };
  const saveReport = createReportWriter(output, report);

  function describe(value, action) {
    if (value === null || value === undefined || value === '') return { kind: 'empty' };
    if (action === 'musicUrl' || action === 'pic' || action === 'play') {
      const url = typeof value === 'string' ? value : value?.url;
      if (typeof url === 'string' && /^https?:\/\//.test(url)) return { kind: 'url' };
    }
    if (action === 'lyric') {
      const lyric = typeof value === 'string' ? value : value?.lyric;
      if (typeof lyric === 'string') return { kind: 'lyric', characters: lyric.length };
    }
    if (Array.isArray(value)) return { kind: 'array', count: value.length };
    if (typeof value === 'object') {
      const list = value.list ?? value.data?.list ?? (Array.isArray(value.data) ? value.data : undefined);
      return { kind: 'object', ...(Array.isArray(list) ? { count: list.length } : {}) };
    }
    return { kind: typeof value };
  }

  function firstRecording(value) {
    const list = Array.isArray(value) ? value : value?.list ?? value?.data?.list ?? value?.data;
    if (!Array.isArray(list) || !list[0] || typeof list[0] !== 'object') return null;
    return list[0].source_data ?? list[0].musicInfo ?? list[0];
  }

  function countPanPlaceholders(value) {
    let count = 0; const stack = [value];
    while (stack.length) {
      const item = stack.pop();
      if (typeof item === 'string') { const matches = item.match(/_meow|pan:\/\/|quark|\buc\b|\bali\b|baidu|\b115\b/gi); count += matches?.length ?? 0; }
      else if (Array.isArray(item)) stack.push(...item);
      else if (item && typeof item === 'object') { for (const [key, child] of Object.entries(item)) { if (/_meow|pan|quark|uc|ali|baidu|115/i.test(key)) count++; stack.push(child); } }
    }
    return count;
  }

  function diagnostic({ kind, reason, reference, member, dependency, line, column, operation, code, statusCode }) {
    return { kind, reason, reference, member, dependency, line, column, operation, code, statusCode };
  }

  function catRecord(records, file, siteId, operation) {
    const stem = file.replace(/\.js$/i, '');
    for (const root of [records[file], records[stem], records]) {
      const site = root?.sites?.[siteId] ?? root?.[siteId];
      const value = site?.actions?.[operation] ?? site?.[operation];
      if (value && typeof value === 'object' && !Array.isArray(value)) return structuredClone(value);
    }
    return null;
  }

  function catList(value) {
    if (Array.isArray(value?.list)) return value.list;
    if (Array.isArray(value?.data?.list)) return value.data.list;
    if (Array.isArray(value?.data)) return value.data;
    return [];
  }

  function catItemId(value) {
    const item = catList(value).find(candidate => candidate && typeof candidate === 'object');
    const id = item?.vod_id ?? item?.id ?? item?.url;
    return typeof id === 'string' && id ? id : null;
  }

  function catCategoryId(value) {
    const item = (Array.isArray(value?.class) ? value.class : Array.isArray(value?.data?.class) ? value.data.class : [])
      .find(candidate => candidate && typeof candidate === 'object');
    const id = item?.type_id ?? item?.id;
    return typeof id === 'string' && id ? id : Number.isSafeInteger(id) ? String(id) : null;
  }

  function catPlaySeed(value) {
    const item = catList(value).find(candidate => candidate && typeof candidate === 'object');
    if (!item || typeof item.vod_play_from !== 'string' || typeof item.vod_play_url !== 'string') return null;
    const flags = item.vod_play_from.split('$$$');
    const lines = item.vod_play_url.split('$$$');
    for (let index = 0; index < lines.length; index++) {
      const episode = lines[index].split('#').find(Boolean);
      if (!episode) continue;
      const separator = episode.indexOf('$');
      const id = separator < 0 ? episode : episode.slice(separator + 1);
      if (id) return { flag: flags[index] ?? flags[0] ?? '', id, flags };
    }
    return null;
  }

  function deriveCatPayload(operation, state) {
    if (operation === 'init') return { ext: {} };
    if (operation === 'home') return { filter: true };
    if (operation === 'homeVod' || operation === 'homeVideo') return {};
    if (operation === 'search') return { wd: '海阔天空', quick: false, page: 1 };
    if (operation === 'category') return state.categoryId
      ? { id: state.categoryId, page: 1, filter: true, filters: {} } : null;
    if (operation === 'detail') return state.detailId ? { id: state.detailId } : null;
    if (operation === 'play') return state.play ? { ...state.play } : null;
    if (operation === 'report' || operation === 'watchReport') return state.play ? {
      ...state.play, event: 'progress', position: 1, duration: 60,
      positionSeconds: 1, durationSeconds: 60,
    } : null;
    if (['test', 'support', 'filters', 'thumb'].includes(operation)) return {};
    return null;
  }

  const batches = new Set(), concurrency = 4;
  async function acceptLx(file) {
    const audit = [], diagnostics = [];
    const row = { file, actions: [] };
    let startupAuditEnd = 0, startupDiagnosticsEnd = 0;
    const startupPending = new Set();
    const { createNodeNetwork, createScriptHost, ScriptHostError } = await import(pathToFileURL(
      options.payload ? join(options.payload, 'node_modules/@meowfilm/script-host/src/index.js')
        : join(root, 'packages/script-host/src/index.js')).href);
    const network = createNodeNetwork();
    const temporary = join(root, 'tmp/test-results/script-sources');
    await mkdir(temporary, { recursive: true });
    const dataRoot = await mkdtemp(join(temporary, 'lx-runtime-'));
    const module = createMusicScriptModule({
      dataRoot,
      hostFactory: input => createScriptHost({ ...input, ...sourceDiagnosticObservers(diagnostics) }),
      network: async input => {
        const event = { requestId: input.scope.requestId, siteId: input.scope.siteId,
          mode: options.live ? 'live' : 'blocked', finished: false };
        audit.push(event);
        try {
          if (!options.live) throw new ScriptHostError('NETWORK_ERROR');
          const reply = await network(input);
          event.statusCode = reply.statusCode;
          classifyJsonResponseBody(
            reply.body,
            event,
            /密钥.*(?:无效|缺失|错误|过期)|(?:invalid|missing|expired).*api.?key|api.?key.*(?:required|missing|invalid)|token.*(?:expired|invalid)/i,
          );
          return reply;
        } catch (error) { event.code = error.code ?? 'NETWORK_ERROR'; throw error; }
        finally { event.finished = true; }
      },
    });
    let transport;
    try {
      transport = await openHttp(module);
      const rpc = (name, params) => transport.client.call(`music.script.${name}`, params);
      const bytes = await readFile(join(directory, file));
      const installationId = randomUUID();
      const uploaded = await transport.client.upload('music', installationId, 1, bytes, { basename: file });
      if (!uploaded.ok) throw Object.assign(new Error(), { code: uploaded.code });
      row.contentHash = uploaded.value.contentHash;
      const imported = await rpc('sources.add', { installationId, sourceRevision: 1 });
      if (!imported.ok) throw Object.assign(new Error(), { code: imported.code });
      const start = Date.now();
      const loaded = await rpc('sources.enable', { installationId });
      row.initializationMs = Date.now() - start;
      if (!loaded.ok) throw Object.assign(new Error(), { code: loaded.code });
      row.initializationNetwork = audit.map(({ finished, statusCode, code }) =>
        ({ state: finished ? 'completed' : 'pending', statusCode, code }));
      row.initializationDiagnostics = diagnostics.map(diagnostic);
      startupAuditEnd = audit.length; startupDiagnosticsEnd = diagnostics.length;
      for (const event of audit) if (!event.finished) startupPending.add(event);
      const instance = loaded.value.item;
      row.initialization = 'ready';
      row.capabilities = Object.fromEntries(Object.entries(instance.capabilities).map(([site, cap]) =>
        [site, { actions: cap.actions, qualitys: cap.qualitys }]));
      const allSites = Object.entries(instance.capabilities);
      const selectedSites = options.site ? allSites.filter(([site]) => options.site.split(',').includes(site)) : allSites;
      if (options.site && !selectedSites.length) { process.stderr.write(`Error: No matching site: ${options.site}\n`); process.exitCode = 1; return; }
      let skippedActions = 0;
      if (options.live && !options.discoverOnly) {
        for (const [siteId, cap] of selectedSites) {
          let recording = Array.isArray(records[siteId]) ? records[siteId][0] : records[siteId];
          const actions = [...cap.actions].sort((a, b) =>
            Number(!['search', 'musicSearch'].includes(a)) - Number(!['search', 'musicSearch'].includes(b)));
          const selectedActions = options.actions ? new Set(options.actions.split(',')) : null;
          for (const operation of actions) {
            if (selectedActions && !selectedActions.has(operation)) { skippedActions++; continue; }
            const entry = { siteId, operation };
            const search = ['search', 'musicSearch'].includes(operation);
            if (!search && !recording) {
              entry.state = 'input_required'; row.actions.push(entry); continue;
            }
            const before = audit.length, beforeDiagnostic = diagnostics.length, began = Date.now();
            const payload = search ? { keyword: '海阔天空', page: 1, limit: 10, pagesize: 10 }
              : { musicInfo: recording, ...(operation === 'musicUrl' ? { quality:
                cap.qualitys.includes('128k') ? '128k' : cap.qualitys[0] ?? null } : {}) };
            const reply = await rpc('invoke', { installationId, siteId, operation, payload });
            entry.elapsedMs = Date.now() - began;
            entry.network = audit.slice(before)
              .map(({ requestId, statusCode, code, bodyKind, businessCode, responseReason }) =>
                ({ scope: requestId === null ? 'session' : 'request', statusCode, code, bodyKind, businessCode, responseReason }));
            entry.diagnostics = diagnostics.slice(beforeDiagnostic).filter(event => event.requestId !== null)
              .map(diagnostic);
            if (reply.ok) {
              entry.state = 'returned';
              row.panPlaceholders = (row.panPlaceholders ?? 0) + countPanPlaceholders(reply.value);
              entry.result = describe(reply.value, operation);
              if (options.probeMedia && operation === 'musicUrl' && entry.result.kind === 'url')
                entry.media = await probeMedia(reply.value);
              if (search) recording = firstRecording(reply.value) ?? recording;
            } else {
              entry.code = reply.code;
              entry.state = classifySourceFailure(options.kind, reply, entry.network, entry.diagnostics);
            }
            row.actions.push(entry);
          }
        }
      } else { row.skippedSites = allSites.length - selectedSites.length + (options.discoverOnly ? selectedSites.length : 0); row.skippedActions = selectedSites.reduce((n,[,cap])=>n+cap.actions.length,0); }
      row.skippedActions = (row.skippedActions ?? 0) + skippedActions;
      const unloaded = await rpc('sources.disable', { installationId });
      if (!unloaded.ok) row.unloadCode = unloaded.code;
    } catch (error) { row.initialization = 'failed'; row.code = error.code ?? 'HOST_ERROR'; }
    finally {
      try {
        const close = await module.close();
        row.cleanup = close.ok ? 'complete' : close.code;
      } catch (error) { row.cleanup = error.code ?? 'SCRIPT_CLEANUP'; }
      try { await transport?.close(); } catch (error) { row.cleanup = error.code ?? 'SCRIPT_CLEANUP'; }
      await rm(dataRoot, { recursive: true, force: true });
      if (row.initialization === 'ready') {
        row.backgroundNetwork = audit.filter((event, index) => event.requestId === null &&
          (index >= startupAuditEnd || startupPending.has(event)))
          .map(({ finished, statusCode, code }) =>
            ({ state: finished ? 'completed' : 'pending', statusCode, code }));
        row.backgroundDiagnostics = diagnostics.slice(startupDiagnosticsEnd).filter(event => event.requestId === null)
          .map(diagnostic);
      }
      row.initializationNetwork ??= audit.map(({ finished, statusCode, code }) =>
        ({ state: finished ? 'completed' : 'pending', statusCode, code }));
      row.initializationDiagnostics ??= diagnostics.map(diagnostic);
      report.rows.push(row);
      await saveReport();
      console.log(JSON.stringify({ file, initialization: row.initialization,
        returned: row.actions.filter(action => action.state === 'returned').length,
        failed: row.actions.filter(action => ['upstream_failure', 'requires_diagnosis'].includes(action.state)).length,
        code: row.code, cleanup: row.cleanup }));
    }
  }

  async function acceptCat(file, index) {
    const id = `accept-${index}`, audit = [], diagnostics = [];
    const row = { file, actions: [] };
    let initializationAuditEnd, initializationDiagnosticsEnd, initializationNetwork;
    let progressAt = Date.now();
    let dataRoot, module, instance, transport;
    const { createCatRuntime } = await import(pathToFileURL(
      options.payload ? join(options.payload, 'node_modules/@meowfilm/script-host/src/index.js')
        : join(root, 'packages/script-host/src/index.js')).href);
    const pendingNetwork = new Map();
    const observeNetwork = input => {
      const key = `${input.scope.installationId}/${input.scope.generation}/${input.networkId}`;
      if (input.phase === 'request') {
        const event = { requestId: input.scope.requestId, siteId: input.scope.siteId,
          mode: 'live', finished: false };
        audit.push(event);
        pendingNetwork.set(key, event);
        return;
      }
      const event = pendingNetwork.get(key);
      if (!event) return;
      if (input.phase === 'response') event.statusCode = input.statusCode;
      else if (input.phase === 'error') event.code = input.code;
      event.finished = true;
      pendingNetwork.delete(key);
    };
    try {
      const temporary = join(root, 'tmp/test-results/script-sources');
      await mkdir(temporary, { recursive: true });
      dataRoot = await mkdtemp(join(temporary, 'cat-runtime-'));
      module = createCatScriptModule({
        dataRoot,
        runtimeFactory: input => createCatRuntime({ ...input, onNetwork: observeNetwork,
          ...sourceDiagnosticObservers(diagnostics) }),
      });
      transport = await openHttp(module);
      const rpc = (name, params = {}) => transport.client.call(`cat.script.${name}`, params);
      const bytes = await readFile(join(directory, file));
      const uploaded = await transport.client.upload('cat', id, 1, bytes);
      if (!uploaded.ok) throw Object.assign(new Error(), { code: uploaded.code });
      row.contentHash = uploaded.value.contentHash;
      const start = Date.now();
      const installed = await rpc('install', {
        installationId: id, sourceRevision: 1, version: 'acceptance', enabled: true,
        config: {},
      });
      initializationAuditEnd = audit.length;
      initializationDiagnosticsEnd = diagnostics.length;
      initializationNetwork = audit.map(({ finished, statusCode, code }) =>
        ({ state: finished ? 'completed' : 'pending', statusCode, code }));
      row.initializationMs = Date.now() - start;
      if (!installed.ok) throw Object.assign(new Error(), { code: installed.code });
      instance = installed.value;
      row.initialization = instance?.state === 'ready' ? 'ready' : 'failed';
      if (row.initialization !== 'ready')
        throw Object.assign(new Error(), { code: instance?.error ?? 'SCRIPT_PROTOCOL_ERROR' });
      row.capabilities = Object.fromEntries((instance.sites ?? []).map(site =>
        [site.key, { actions: site.actions ?? [], methods: site.methods,
          discovery: site.discovery, name: site.name }]));
      const priority = ['init', 'home', 'homeVod', 'homeVideo', 'search', 'category', 'detail', 'play',
        'proxy', 'report', 'watchReport'];
      const allSites = instance.sites ?? [];
      const anySiteHasActions = allSites.some(candidate => candidate.actions?.length);
      const selectedSites = options.site ? allSites.filter(site => options.site.split(',').includes(site.key)) : allSites;
      if (options.site && selectedSites.length === 0) { process.stderr.write(`Error: No matching site: ${options.site}\n`); process.exitCode = 1; return; }
      let skippedSites = allSites.length - selectedSites.length, skippedActions = 0;
      for (const site of selectedSites) {
        const actions = [...new Set(site.actions ?? [])].sort((left, right) => {
          const a = priority.indexOf(left), b = priority.indexOf(right);
          return (a < 0 ? priority.length : a) - (b < 0 ? priority.length : b) || left.localeCompare(right);
        });
        if (!actions.length) {
          const observedEmpty = site.discovery === 'registered-routes' && anySiteHasActions;
          row.actions.push({ siteId: site.key, operation: 'discover',
            state: observedEmpty ? 'no_actions' : 'requires_diagnosis',
            reason: observedEmpty ? 'no_registered_actions' : 'actions_undiscovered' });
          continue;
        }
        if (!options.live || options.discoverOnly) { skippedSites++; skippedActions += actions.length; continue; }
        const state = {};
        for (const operation of actions) {
          if (options.actions && !options.actions.split(',').includes(operation)) { skippedActions++; continue; }
          const entry = { siteId: site.key, operation };
          const payload = catRecord(records, file, site.key, operation) ?? deriveCatPayload(operation, state);
          if (!payload) {
            entry.state = 'input_required'; row.actions.push(entry); continue;
          }
          const before = audit.length, beforeDiagnostic = diagnostics.length, began = Date.now();
          let reply;
          try {
            reply = await rpc('invoke', {
              installationId: id, generation: instance.generation, siteId: site.key, operation, payload,
            });
          } catch (error) { reply = { ok: false, code: error.code ?? 'HOST_ERROR' }; }
          entry.elapsedMs = Date.now() - began;
          entry.network = audit.slice(before)
            .map(({ requestId, finished, statusCode, code, businessCode, responseReason }) =>
              ({ scope: requestId === null ? 'session' : 'request',
                state: finished ? 'completed' : 'pending',
                statusCode, code, businessCode, responseReason }));
          entry.diagnostics = diagnostics.slice(beforeDiagnostic).filter(event => event.requestId !== null)
            .map(diagnostic);
          if (reply.ok) {
            entry.state = 'returned'; row.panPlaceholders = (row.panPlaceholders ?? 0) + countPanPlaceholders(reply.value); entry.result = describe(reply.value, operation);
            state.categoryId ??= catCategoryId(reply.value);
            state.detailId ??= catItemId(reply.value);
            state.play ??= catPlaySeed(reply.value);
            if (options.probeMedia && operation === 'play' && entry.result.kind === 'url')
              entry.media = await probeMedia(reply.value);
          } else {
            entry.code = reply.code;
            entry.state = classifySourceFailure(options.kind, reply, entry.network, entry.diagnostics);
          }
          row.actions.push(entry);
          if (Date.now() - progressAt >= 30000) {
            progressAt = Date.now();
            console.log(JSON.stringify({ file, phase: 'actions', processed: row.actions.length }));
          }
        }
      }
      row.skippedSites = skippedSites; row.skippedActions = skippedActions;
      const removed = await rpc('uninstall', { installationId: id });
      if (!removed.ok) row.unloadCode = removed.code;
    } catch (error) {
      row.initialization ??= 'failed';
      row.code = error.code ?? 'HOST_ERROR';
      if (row.initialization === 'failed') row.initializationFailure = classifySourceFailure('cat',
        { code: row.code }, audit.slice(0, initializationAuditEnd ?? audit.length)
          .map(event => ({ ...event, scope: 'startup' })),
        diagnostics.slice(0, initializationDiagnosticsEnd ?? diagnostics.length));
    } finally {
      try {
        await module?.close();
        row.cleanup = 'complete';
      } catch (error) { row.cleanup = error.code ?? 'SCRIPT_CLEANUP'; }
      try { await transport?.close(); } catch (error) { row.cleanup = error.code ?? 'SCRIPT_CLEANUP'; }
      if (dataRoot) {
        try { await rm(dataRoot, { recursive: true, force: true }); }
        catch { row.cleanup = 'SCRIPT_CLEANUP'; }
      }
      row.initializationNetwork = initializationNetwork ?? audit.slice(0, initializationAuditEnd ?? audit.length)
        .map(({ finished, statusCode, code }) =>
          ({ state: finished ? 'completed' : 'pending', statusCode, code }));
      row.initializationDiagnostics = diagnostics.slice(0, initializationDiagnosticsEnd ?? diagnostics.length)
        .map(diagnostic);
      report.rows.push(row);
      await saveReport();
      console.log(JSON.stringify({ file, initialization: row.initialization,
        returned: row.actions.filter(action => action.state === 'returned').length,
        failed: row.actions.filter(action => ['upstream_failure', 'requires_diagnosis'].includes(action.state)).length,
        code: row.code, cleanup: row.cleanup }));
    }
  }

  const accept = options.kind === 'cat' ? acceptCat : acceptLx;
  try {
    for (const [index, file] of files.entries()) {
      const task = accept(file, index);
      batches.add(task);
      task.finally(() => batches.delete(task)).catch(() => {});
      if (batches.size >= concurrency) await Promise.race(batches);
    }
    await Promise.all(batches);
    report.rows.sort((a, b) => a.file.localeCompare(b.file));
    report.summary = {
      discoverOnly: Boolean(options.discoverOnly), skippedSites: report.rows.reduce((n, row) => n + (row.skippedSites ?? 0), 0), skippedActions: report.rows.reduce((n, row) => n + (row.skippedActions ?? 0), 0),
      discoveryModes: report.rows.flatMap(row => Object.values(row.capabilities ?? {}).map(cap => cap.discovery ?? 'unknown')).reduce((acc, mode) => { acc[mode] = (acc[mode] ?? 0) + 1; return acc; }, {}),
      panPlaceholders: report.rows.reduce((count, row) => count + (row.panPlaceholders ?? 0), 0),
      scripts: report.rows.length,
      initialized: report.rows.filter(row => row.initialization === 'ready').length,
      declaredActions: report.rows.reduce((sum, row) => sum +
        Object.values(row.capabilities ?? {}).reduce((count, cap) => count + cap.actions.length, 0), 0),
      invokedActions: report.rows.flatMap(row => row.actions).filter(action => action.elapsedMs !== undefined).length,
      returned: report.rows.flatMap(row => row.actions).filter(action => action.state === 'returned').length,
      upstreamFailures: report.rows.flatMap(row => row.actions).filter(action => action.state === 'upstream_failure').length,
      requiresDiagnosis: report.rows.flatMap(row => row.actions).filter(action => action.state === 'requires_diagnosis').length,
      sitesWithoutActions: report.rows.flatMap(row => row.actions).filter(action => action.state === 'no_actions').length,
      hostFailures: report.rows.flatMap(row => row.actions).filter(action => action.state === 'host_failure').length,
      runtimeLimits: report.rows.flatMap(row => row.actions).filter(action => action.state === 'runtime_limit').length,
      inputRequired: report.rows.flatMap(row => row.actions).filter(action => action.state === 'input_required').length,
      configurationRequired: report.rows.flatMap(row => row.actions).filter(action => action.state === 'configuration_required').length,
      scriptRejected: report.rows.flatMap(row => row.actions).filter(action => action.state === 'script_rejected').length,
      mediaDetected: report.rows.flatMap(row => row.actions).filter(action => action.media?.state === 'media_detected').length,
      cleanupFailures: report.rows.filter(row => row.cleanup !== 'complete').length,
      unloadFailures: report.rows.filter(row => row.unloadCode).length,
    };
    await saveReport();
    console.log(JSON.stringify(report.summary));
    if (report.summary.initialized !== report.summary.scripts || report.summary.cleanupFailures ||
      report.summary.unloadFailures || report.summary.hostFailures ||
      report.summary.runtimeLimits || report.summary.requiresDiagnosis ||
      report.summary.scriptRejected) process.exitCode = 1;
  } finally {
    await Promise.allSettled([...batches]);
    await Promise.allSettled([saveReport.flush()]);
    hook?.deregister();
    if (remoteTemp) await rm(remoteTemp, { recursive: true, force: true });
  }
}
