import { createHash, randomUUID } from 'node:crypto';
import { mkdir, mkdtemp, readFile, realpath, rename, rm, writeFile } from 'node:fs/promises';
import { createRequire, registerHooks } from 'node:module';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { inside } from './shared/build-utils.mjs';
import { createSourceDiagnostics } from './source-acceptance-diagnostics.mjs';

export function createReportWriter(output, report) {
  let writing = Promise.resolve();
  function saveReport() {
    const bytes = `${JSON.stringify(report, null, 2)}\n`;
    writing = writing.then(async () => {
      await mkdir(dirname(output), { recursive: true });
      await writeFile(`${output}.tmp`, bytes);
      await rename(`${output}.tmp`, output);
    });
    return writing;
  }
  saveReport.flush = () => writing;
  return saveReport;
}

export function classifyJsonResponseBody(rawBody, event, configurationPattern) {
  try {
    const body = JSON.parse(Buffer.from(rawBody ?? []).toString());
    event.bodyKind = 'json';
    const code = body?.code ?? body?.status ?? body?.err_code ?? body?.error_code;
    if (typeof code === 'number' && Number.isSafeInteger(code) && Math.abs(code) <= 999999) {
      event.businessCode = code;
    } else if (typeof code === 'string' && /^-?\d{1,6}$/.test(code)) {
      event.businessCode = Number(code);
    }
    const message = String(body?.message ?? body?.msg ?? body?.error ?? '');
    if (configurationPattern.test(message)) event.responseReason = 'configuration';
    const error = body?.err_code ?? body?.error_code ?? body?.errcode;
    const emptyData = body && typeof body === 'object' &&
      (body.data === null || Array.isArray(body.resource) && body.resource.length === 0 ||
        body.data && typeof body.data === 'object' && Object.hasOwn(body.data, 'url') && !body.data.url);
    if (body?.success === false || body?.status === false ||
        body?.status === 0 && error !== undefined ||
        typeof error === 'number' && error !== 0 || emptyData) {
      event.responseReason ??= 'upstream';
    }
  } catch {
    event.bodyKind = 'non_json';
  }
}

export async function preparePayloadRuntime(payloadPath, {
  incompleteError = 'Incomplete runtime payload',
  escapeError = 'Runtime dependency escaped payload',
} = {}) {
  const payloadRoot = await realpath(payloadPath);
  let manifest;
  try { manifest = JSON.parse(await readFile(join(payloadRoot, 'runtime-manifest.json'), 'utf8')); }
  catch { throw new Error(incompleteError); }
  if (manifest?.status !== 'complete' || !Array.isArray(manifest.files)) {
    throw new Error(incompleteError);
  }
  for (const file of manifest.files) {
    const path = resolve(payloadRoot, file.path);
    if (!inside(payloadRoot, path) || !inside(payloadRoot, await realpath(path))) throw new Error(escapeError);
    const bytes = await readFile(path);
    if (createHash('sha256').update(bytes).digest('hex') !== file.sha256) throw new Error(incompleteError);
  }
  const hook = registerHooks({
    resolve(specifier, context, next) {
      const result = next(specifier, context);
      if (result.url.startsWith('file:')) {
        const path = fileURLToPath(result.url);
        if (!inside(payloadRoot, path) && resolve(path) !== resolve(payloadRoot)) {
          throw new Error(escapeError);
        }
      }
      return result;
    },
  });
  return { payloadRoot, hook };
}

export async function loadAcceptanceHttp(runtimeDirectory, hasPayload) {
  const load = specifier => import(hasPayload
    ? pathToFileURL(createRequire(join(runtimeDirectory, 'package.json')).resolve(specifier)).href : specifier);
  const [{ createStorageHost }, { createDesktopStorageDriver }] = await Promise.all([
    load('@meowfilm/storage'), load('@meowfilm/storage/native'),
  ]);
  const [{ createAppRuntime }, { contracts }, { createNodeDebug }] = await Promise.all([
    import(pathToFileURL(join(runtimeDirectory, 'bootstrap.mjs')).href),
    import(pathToFileURL(join(runtimeDirectory, 'contracts.mjs')).href),
    import(pathToFileURL(join(runtimeDirectory, 'debug.mjs')).href),
  ]);
  function createAcceptanceClient(baseUrl) {
    const prefixes = Object.entries(contracts);
    return {
      async call(method, params = {}) {
        const match = prefixes.find(([, spec]) => method.startsWith(spec.prefix));
        if (!match) throw new Error(`Unknown method: ${method}`);
        const [id, spec] = match;
        const response = await fetch(`${baseUrl}/v1/${id}/${method.slice(spec.prefix.length)}`, {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify(params),
        });
        return response.json();
      },
      async upload(module, id, sourceRevision, bytes, { basename } = {}) {
        const query = basename === undefined ? '' : `?basename=${encodeURIComponent(basename)}`;
        const response = await fetch(
          `${baseUrl}/v1/${module}/sources/${encodeURIComponent(id)}/${sourceRevision}${query}`,
          { method: 'PUT', headers: { 'content-type': 'application/octet-stream' }, body: bytes },
        );
        return response.json();
      },
      async settingsChanged(change) {
        const response = await fetch(`${baseUrl}/v1/settings/changed`, {
          method: 'POST', headers: { 'content-type': 'application/json' },
          body: JSON.stringify(change),
        });
        return response.json();
      },
    };
  }
  return async function openHttp(createModule, { audit, diagnostics, target = 'standalone', settingsChanged } = {}) {
    const sessionId = randomUUID();
    const temporary = fileURLToPath(new URL('../tmp/test-results/script-sources/', import.meta.url));
    await mkdir(temporary, { recursive: true });
    const dataRoot = await mkdtemp(join(temporary, 'runtime-'));
    const sessionDir = join(dataRoot, 'debug');
    const debug = createNodeDebug({ enabled: true, sessionId, sessionDir,
      inlineLimit: 0, eventBytesLimit: 0, modules: ['all'] });
    const storageHost = createStorageHost({ driver: createDesktopStorageDriver, target });
    const collect = createSourceDiagnostics(sessionDir, audit, diagnostics);
    let runtime;
    async function close() {
      try { await runtime?.close(); }
      finally {
        try { await storageHost.close(); }
        finally {
          try { await debug?.close?.(); await collect(); }
          finally { await rm(dataRoot, { recursive: true, force: true }); }
        }
      }
    }
    try {
      const module = await createModule({ dataRoot, storageHost, openDatabase: storageHost.openDatabase, debug });
      runtime = createAppRuntime({ sessionId, modules: [module], debug, storageHost,
        ...(settingsChanged ? { settingsChanged: change => settingsChanged(change, module) } : {}) });
      await runtime.start();
      const client = createAcceptanceClient(runtime.baseUrl);
      return {
        client: {
          async call(...args) { try { return await client.call(...args); } finally { await collect(); } },
          async upload(...args) { try { return await client.upload(...args); } finally { await collect(); } },
          async settingsChanged(...args) { try { return await client.settingsChanged(...args); } finally { await collect(); } },
        },
        dataRoot,
        openDatabase: storageHost.openDatabase,
        close,
      };
    } catch (error) {
      await close();
      throw error;
    }
  };
}

export async function probeMedia(value) {
  const candidate = typeof value === 'string' ? { url: value } : value;
  let url;
  try { url = new URL(candidate?.url); } catch { return { state: 'invalid_url' }; }
  if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) {
    return { state: 'invalid_url' };
  }
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 5000);
  let reader;
  try {
    const headers = {};
    for (const [key, input] of Object.entries(candidate?.headers ?? candidate?.header ?? {})) {
      if (typeof input === 'string' && !/^(?:host|content-length|transfer-encoding)$/i.test(key)) {
        headers[key] = input;
      }
    }
    const response = await fetch(url, {
      headers: { ...headers, Range: 'bytes=0-1023' },
      signal: controller.signal,
    });
    if (!response.ok) return { state: 'upstream_failure', statusCode: response.status };
    reader = response.body?.getReader();
    const chunks = [];
    let size = 0;
    while (reader && size < 1024) {
      const part = await reader.read();
      if (part.done) break;
      chunks.push(Buffer.from(part.value.subarray(0, 1024 - size)));
      size += chunks.at(-1).length;
    }
    const bytes = Buffer.concat(chunks), magic = bytes.subarray(0, 16).toString('latin1');
    const media = /^ID3|^fLaC|^OggS|^RIFF|^#EXTM3U/.test(magic) ||
      bytes.length > 1 && bytes[0] === 255 && (bytes[1] & 224) === 224 ||
      bytes.subarray(4, 8).toString() === 'ftyp';
    return { state: media ? 'media_detected' : 'unverified_content', statusCode: response.status, bytes: size };
  } catch { return { state: 'upstream_failure' }; }
  finally {
    try { await reader?.cancel(); } catch { /* Request abort below also releases transport. */ }
    controller.abort();
    clearTimeout(timer);
  }
}
