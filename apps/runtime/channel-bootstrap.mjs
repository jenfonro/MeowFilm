import { isAbsolute, join, resolve } from 'node:path';
import { readFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';
import { BridgeError, HTTP_PROTOCOL, decodeJSONValue, validateSession } from '@meowfilm/runtime-bridge';
import { registerProtectedPort } from '@meowfilm/runtime-bridge/transport';
import { createStorageHost } from '@meowfilm/storage';
import { createAppRuntime, closeModulesInOrder } from './bootstrap.mjs';
import { createNodeDebug, parseDebugHandshake, serializeDebugError } from './debug.mjs';
import { assembleAppModules } from './entry.mjs';

const DEBUG_ERROR_SYMBOL = Symbol.for('meowfilm.platformBootstrapDebug');

function parseChannelConfiguration(bytes, { expectedSessionId } = {}) {
  const value = decodeJSONValue(bytes);
  if (value === null || typeof value !== 'object' || Array.isArray(value) || Object.keys(value).some(key => !['sessionId', 'sessionToken', 'dataRoot', 'debug'].includes(key)) ||
      !Object.hasOwn(value, 'sessionId') ||
      !Object.hasOwn(value, 'dataRoot') ||
      value.sessionToken !== undefined && (typeof value.sessionToken !== 'string' || !value.sessionToken) ||
      typeof value.dataRoot !== 'string' || !isAbsolute(value.dataRoot)) {
    throw new BridgeError('INVALID_REQUEST');
  }
  if (expectedSessionId !== undefined && value.sessionId !== expectedSessionId) {
    throw new BridgeError('INVALID_REQUEST');
  }
  validateSession({ sessionId: value.sessionId });
  const debug = Object.hasOwn(value, 'debug') && value.debug !== undefined
    ? parseDebugHandshake(value.debug)
    : null;
  return Object.freeze({
    ...value,
    dataRoot: resolve(value.dataRoot),
    debug,
  });
}

/**
 * Shared private-channel bootstrap used by both iOS (socketpair) and Windows (Named Pipe).
 * Protocol: one JSON configuration line in,
 * one JSON ready line (`{ protocol, baseUrl }`) out, then lifetime EOF/error drain.
 */
export async function startRuntimeOnChannel(stream, {
  platform,
  product = 'aggregate',
  expectedSessionId,
  storageDriver,
  storageInitialize,
  timeout = 0,
  signal,
  onStage = () => {},
  bufferedStages = [],
  installProcessHooks,
  onStartedCloseFailure,
  wrapError = false,
} = {}) {
  const sub = `${platform}.bootstrap`;
  let debug = null;
  let activeSessionId = expectedSessionId;
  let runtime, assembling, startingRuntime, settingsChanged, closing, stopError, storageHost;
  let started = false, stopped = false, configured = false;
  let length = 0, chunks = [];
  let acceptConfig, rejectConfig, rejectStopped;
  let removeProcessHooks;
  const protectedPorts = new Set();

  const config = new Promise((yes, no) => { acceptConfig = yes; rejectConfig = no; });
  const interrupted = new Promise((_, no) => { rejectStopped = no; });
  interrupted.catch(() => {});

  const log = (level, event, data, extra = {}) => {
    if (!debug) return;
    debug.emit({ level, cat: 'runtime-node', sub, event, data, ...extra });
  };

  const recordStage = stage => {
    onStage(stage);
    if (debug) {
      log('info', 'bootstrap.stage', { stage });
    } else if (bufferedStages.length < 16) {
      bufferedStages.push({ stage, ts: new Date().toISOString() });
    }
  };

  let timer;
  const close = () => {
    if (closing) return closing;
    stopped = true;
    clearTimeout(timer);
    signal?.removeEventListener('abort', cancelled);
    chunks = [];
    removeProcessHooks?.();
    removeProcessHooks = undefined;
    const closeStart = debug ? performance.now() : 0;
    log('info', 'bootstrap.close.begin', activeSessionId ? { sessionId: activeSessionId } : undefined);
    closing = (async () => {
      let firstError;
      const capture = error => { if (!firstError && error) firstError = error; };
      try {
        const assembled = await assembling?.catch(error => { capture(error); return null; });
        await startingRuntime?.catch(capture);
        if (runtime) await runtime.close().catch(capture);
        else if (assembled?.modules) await closeModulesInOrder(assembled.modules, { debug }).catch(capture);
        await storageHost?.close().catch(capture);
      } catch (error) { capture(error); }
      try { for (const release of protectedPorts) release(); } catch (error) { capture(error); }
      protectedPorts.clear();
      stream.off('data', data);
      stream.off('end', ended);
      stream.off('close', ended);
      stream.off('error', ended);
      if (!stream.closed) {
        await new Promise(done => { stream.once('close', done); stream.destroy(); });
      }
      if (firstError) log('error', 'bootstrap.close.error', activeSessionId ? { sessionId: activeSessionId } : undefined,
        { durationMs: debug ? performance.now() - closeStart : undefined, error: firstError });
      else log('info', 'bootstrap.close.end', activeSessionId ? { sessionId: activeSessionId } : undefined,
        { durationMs: debug ? performance.now() - closeStart : undefined });
      try { await debug?.flush?.(); } catch (error) { if (!firstError) firstError = error; }
      if (firstError) throw firstError;
    })();
    return closing;
  };

  const stop = code => {
    if (stopped) return;
    stopError = new BridgeError(code);
    log('warn', 'bootstrap.stop', { ...(activeSessionId ? { sessionId: activeSessionId } : {}), code });
    rejectConfig(stopError);
    rejectStopped(stopError);
    void close().catch(error => { if (started) onStartedCloseFailure?.(error, debug); });
  };

  const ended = () => stop('CLOSED');
  const cancelled = () => stop('CANCELLED');

  if (installProcessHooks) {
    removeProcessHooks = installProcessHooks({
      close,
      getDebug: () => debug,
      getSessionId: () => activeSessionId,
    });
  }

  const data = async bytes => {
    if (stopped) return;
    if (configured) { stop('INVALID_REQUEST'); return; }
    const newline = bytes.indexOf(10);
    if (newline === -1) {
      chunks.push(bytes); length += bytes.length;
      return;
    }
    const head = bytes.subarray(0, newline);
    const remainder = bytes.subarray(newline + 1);
    chunks.push(head); length += head.length;
    configured = true;
    try {
      const value = parseChannelConfiguration(Buffer.concat(chunks, length), { expectedSessionId });
      chunks = []; length = 0;
      activeSessionId = value.sessionId;
      if (value.debug) {
        debug = createNodeDebug(value.debug);
        let controlPort = value.debug.controlPort;
        if (controlPort === undefined && value.debug.sessionDir) {
          try {
            const session = JSON.parse(await readFile(join(value.debug.sessionDir, 'session.json'), 'utf8'));
            if (Number.isInteger(session.port) && session.port > 0 && session.port <= 65535) controlPort = session.port;
          } catch (error) { if (error.code !== 'ENOENT') throw error; }
        }
        if (controlPort !== undefined) protectedPorts.add(registerProtectedPort(controlPort));
        for (const item of bufferedStages.splice(0)) log('info', 'bootstrap.stage', item);
        log('info', 'bootstrap.configured', {
          sessionId: value.sessionId,
          dataRoot: value.dataRoot,
          debug: debug.getConfig(),
        });
      }
      if (remainder.length > 0) throw new BridgeError('INVALID_REQUEST');
      acceptConfig(value);
    } catch (error) {
      log('error', 'bootstrap.config.invalid', activeSessionId ? { sessionId: activeSessionId } : undefined, { error });
      stop('INVALID_REQUEST');
    }
  };

  if (timeout > 0) timer = setTimeout(() => stop('TIMEOUT'), timeout);
  stream.on('data', data);
  stream.once('end', ended);
  stream.once('close', ended);
  stream.on('error', ended);
  signal?.addEventListener('abort', cancelled, { once: true });

  try {
    if (signal?.aborted) stop('CANCELLED');
    if (stream.destroyed || stream.readableEnded) stop('CLOSED');
    recordStage('configuration');
    const configuration = await config;
    if (stopped) throw stopError;
    const startedAt = debug ? performance.now() : 0;
    storageHost = createStorageHost({
      driver: storageDriver,
      initialize: typeof storageInitialize === 'function' ? storageInitialize(configuration) : Boolean(storageInitialize),
      target: platform,
      observer: debug,
    });
    recordStage('assembly');
    assembling = assembleAppModules({
      dataRoot: configuration.dataRoot,
      openDatabase: storageHost.openDatabase,
      debug,
      platform,
      onStage: recordStage,
    });
    const { modules, settingsChanged: onSettingsChanged } = await Promise.race([assembling, interrupted]);
    settingsChanged = onSettingsChanged;
    if (stopped) throw stopError;
    runtime = createAppRuntime({
        product,
        sessionId: configuration.sessionId,
        ...(configuration.sessionToken === undefined ? {} : { sessionToken: configuration.sessionToken }),
        debug,
        storageHost,
        modules,
        ...(settingsChanged ? { settingsChanged } : {}),
      });
    recordStage('listen');
    startingRuntime = Promise.resolve(runtime.start());
    await Promise.race([startingRuntime, interrupted]);
    if (stopped) throw stopError;
    recordStage('endpoint');
    const readyLine = Buffer.from(`${JSON.stringify({ protocol: HTTP_PROTOCOL, baseUrl: runtime.baseUrl })}\n`);
    await Promise.race([
      new Promise((yes, no) => {
        stream.write(readyLine, error => error ? no(new BridgeError('CLOSED')) : yes());
      }),
      interrupted,
    ]);
    if (stopped) throw stopError;
    clearTimeout(timer);
    started = true;
    log('info', 'bootstrap.ready', { sessionId: configuration.sessionId, baseUrl: runtime.baseUrl },
      { durationMs: debug ? performance.now() - startedAt : undefined });
    return Object.freeze({
      get baseUrl() { return runtime.baseUrl; },
      get state() { return runtime.state; },
      rebind: () => runtime.rebind(),
      close,
    });
  } catch (error) {
    const failure = stopped && stopError ? stopError : error;
    log('error', 'bootstrap.failed', activeSessionId ? { sessionId: activeSessionId } : undefined, { error: failure });
    await close().catch(() => {});
    const output = wrapError && !(failure instanceof BridgeError)
      ? new BridgeError(['INVALID_REQUEST', 'METHOD_NOT_FOUND', 'PERMISSION_DENIED', 'CLOSED', 'CANCELLED', 'TIMEOUT', 'INVALID_RESPONSE'].includes(failure?.code) ? failure.code : 'INVALID_RESPONSE')
      : failure;
    if (debug && output && typeof output === 'object' && Object.isExtensible(output)) {
      Object.defineProperty(output, DEBUG_ERROR_SYMBOL, {
        value: { debug, cause: failure },
        enumerable: false,
        configurable: true,
      });
    }
    throw output;
  }
}

export function reportChannelStartFailure({ platform, prefix, error, stage, allowedStages, debug }) {
  let category = 'UNKNOWN';
  try {
    const code = error?.code;
    if (typeof code === 'string' && /^[A-Z0-9_]{1,64}$/.test(code)) category = code;
  } catch { /* Unknown thrown values cannot replace the safe diagnostic. */ }
  if (stage !== undefined) {
    const initialization = allowedStages?.has(stage) ? stage : 'unknown';
    process.stderr.write(`${prefix} stage=${initialization} category=${category}\n`);
  } else if (prefix === 'WINDOWS_RUNTIME_CLOSE_FAILED') {
    process.stderr.write(`${prefix} code=${category}\n`);
  } else {
    process.stderr.write(`${prefix}\n`);
  }
  const debugInfo = error?.[DEBUG_ERROR_SYMBOL];
  const activeDebug = debug ?? debugInfo?.debug;
  const cause = debugInfo?.cause ?? error;
  if (activeDebug) {
    activeDebug.emit({
      level: 'fatal', cat: 'runtime-node', sub: `${platform}.bootstrap`,
      event: prefix === 'WINDOWS_RUNTIME_CLOSE_FAILED' ? 'bootstrap.close_failed' : 'bootstrap.start_failed',
      data: { code: cause?.code ?? null, ...(stage !== undefined ? { stage } : {}) }, error: cause,
    });
  }
  if (prefix === 'WINDOWS_RUNTIME_CLOSE_FAILED') {
    process.stderr.write(`${prefix}_DEBUG ${JSON.stringify(serializeDebugError(cause))}\n`);
  } else if (activeDebug) {
    process.stderr.write(`${prefix}_DEBUG ${JSON.stringify(serializeDebugError(cause))}\n`);
  }
  process.exitCode = 1;
}
