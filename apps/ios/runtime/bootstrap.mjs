import { closeSync } from 'node:fs';
import { Socket } from 'node:net';
import { Duplex } from 'node:stream';
import { BridgeError } from '@meowfilm/runtime-bridge';
import { createNativeStorageDriver } from '@meowfilm/storage/native';
import {
  startRuntimeOnChannel,
  reportChannelStartFailure,
} from '../../runtime/channel-bootstrap.mjs';

const startupStages = new Set([
  'arguments', 'bootstrap-channel', 'configuration', 'assembly',
  'sync', 'music', 'cat', 'source', 'pan', 'tmdb', 'douban', 'film', 'netease', 'music-platform', 'listen', 'endpoint',
]);

/** The only launch argument is an App-owned, connected private descriptor. */
export function parseIOSLaunchArguments(argv) {
  if (!Array.isArray(argv) || argv.length !== 2 || argv[0] !== '--meow-bootstrap-fd' ||
      typeof argv[1] !== 'string' || !/^[1-9][0-9]*$(?![\s\S])/.test(argv[1]) ||
      !Number.isSafeInteger(Number(argv[1])) || Number(argv[1]) < 3 || Number(argv[1]) > 0x7fffffff) {
    throw new BridgeError('INVALID_REQUEST');
  }
  return Object.freeze({ descriptor: Number(argv[1]) });
}

/** An escaped script failure drains this runtime without terminating the iOS host App. */
function installIOSFailureBoundary({ close, getDebug }) {
  const handle = kind => error => {
    try {
      getDebug()?.emit({
        level: kind === 'uncaughtException' ? 'fatal' : 'error',
        cat: 'runtime-node',
        sub: 'ios.bootstrap',
        event: `process.${kind}`,
        error,
      });
    } catch { /* Debug logging must not mask shutdown. */ }
    try { process.stderr.write('IOS_RUNTIME_FAILED\n'); } catch { /* Ignore stderr failure. */ }
    void Promise.resolve().then(() => close()).catch(() => {});
  };
  const onUncaught = handle('uncaughtException');
  const onRejection = handle('unhandledRejection');
  process.on('uncaughtException', onUncaught);
  process.on('unhandledRejection', onRejection);
  return () => {
    process.off('uncaughtException', onUncaught);
    process.off('unhandledRejection', onRejection);
  };
}

/** One embedded executor supervises serial runtime sessions over its private descriptor. */
export async function startIOSAppRuntime({
  product = 'aggregate', argv = process.argv.slice(2), onStage = () => {},
} = {}) {
  const bufferedStages = [];
  const record = stage => {
    onStage(stage);
    bufferedStages.push({ stage, ts: new Date().toISOString() });
  };
  record('arguments');
  const { descriptor } = parseIOSLaunchArguments(argv);
  record('bootstrap-channel');
  let channel;
  try {
    channel = new Socket({ fd: descriptor, readable: true, writable: true, allowHalfOpen: true });
  } catch (error) {
    closeSync(descriptor);
    throw error;
  }
  channel.ref();
  let activeRuntime, activeSessionId, activeDebug;
  let commands = Promise.resolve();
  let stopping;
  const closeActiveSession = async () => {
    const current = activeRuntime;
    if (!current) return;
    try { await current.close(); }
    finally {
      if (activeRuntime === current) {
        activeRuntime = undefined;
        activeSessionId = undefined;
        activeDebug = undefined;
      }
    }
  };
  const removeProcessHooks = installIOSFailureBoundary({
    close: closeActiveSession,
    getDebug: () => activeDebug?.(),
  });
  const write = bytes => new Promise((resolve, reject) => {
    channel.write(bytes, error => error ? reject(error) : resolve());
  });
  const command = async rawLine => {
    let parsedSessionId;
    try {
      const value = JSON.parse(rawLine.toString('utf8'));
      parsedSessionId = value?.sessionId;
      if (value?.op === 'close') {
        try {
          await closeActiveSession();
          await write(`${JSON.stringify({ protocol: 'runtime.http.v1', closed: true, ...(typeof parsedSessionId === 'string' ? { sessionId: parsedSessionId } : {}) })}\n`);
        } catch (error) {
          await write(`${JSON.stringify({ protocol: 'runtime.http.v1', closed: false, error: typeof error?.code === 'string' ? error.code : 'CLOSE_FAILED', ...(typeof parsedSessionId === 'string' ? { sessionId: parsedSessionId } : {}) })}\n`);
        }
        return;
      }
      if (value?.op === 'rebind') {
        if (!activeRuntime || typeof activeRuntime.rebind !== 'function' ||
            (typeof parsedSessionId === 'string' && activeSessionId !== parsedSessionId)) {
          await write(`${JSON.stringify({
            protocol: 'runtime.http.v1',
            error: 'CLOSED',
            ...(typeof parsedSessionId === 'string' ? { sessionId: parsedSessionId } : {}),
          })}\n`);
          return;
        }
        const baseUrl = await activeRuntime.rebind();
        await write(`${JSON.stringify({
          protocol: 'runtime.http.v1',
          baseUrl,
          sessionId: activeSessionId,
        })}\n`);
        return;
      }
      await closeActiveSession();
      const sessionStream = new Duplex({
        read() {},
        write(bytes, encoding, callback) { channel.write(bytes, encoding, callback); },
      });
      const starting = startRuntimeOnChannel(sessionStream, {
        platform: 'ios',
        product,
        storageDriver: createNativeStorageDriver,
        storageInitialize: false,
        onStage,
        bufferedStages: [...bufferedStages],
        installProcessHooks: ({ close, getDebug }) => {
          activeRuntime = { close };
          activeSessionId = parsedSessionId;
          activeDebug = getDebug;
          return () => { activeDebug = undefined; };
        },
      });
      sessionStream.push(Buffer.concat([rawLine, Buffer.from('\n')]));
      activeRuntime = await starting;
      activeSessionId = parsedSessionId;
    } catch (error) {
      await write(`${JSON.stringify({
        protocol: 'runtime.http.v1',
        error: typeof error?.code === 'string' ? error.code : 'INVALID_RESPONSE',
        ...(typeof parsedSessionId === 'string' ? { sessionId: parsedSessionId } : {}),
      })}\n`);
    }
  };
  return new Promise((resolve, reject) => {
    const finish = error => {
      if (stopping) return stopping;
      channel.off('data', data);
      const draining = closeActiveSession();
      stopping = Promise.allSettled([commands, draining]).then(async results => {
        const failed = results.find(result => result.status === 'rejected');
        let trailing;
        try { await closeActiveSession(); } catch (error) { trailing = error; }
        if (error) throw error;
        if (failed) throw failed.reason;
        if (trailing) throw trailing;
      }).finally(() => {
        removeProcessHooks();
        channel.destroy();
      });
      stopping.then(() => error ? reject(error) : resolve(), reject);
      return stopping;
    };
    let pending = Buffer.alloc(0);
    const data = bytes => {
      pending = Buffer.concat([pending, bytes]);
      let newline;
      while ((newline = pending.indexOf(10)) !== -1) {
        const line = pending.subarray(0, newline);
        pending = pending.subarray(newline + 1);
        commands = commands.then(() => stopping ? undefined : command(line));
        commands.catch(error => { void finish(error); });
      }
    };
    channel.on('data', data);
    channel.once('end', () => { void finish(); });
    channel.once('close', () => { void finish(); });
    channel.once('error', error => { void finish(error); });
  });
}

export function reportIOSRuntimeStartFailure(error, stage) {
  reportChannelStartFailure({
    platform: 'ios',
    prefix: 'IOS_RUNTIME_START_FAILED',
    error,
    stage,
    allowedStages: startupStages,
  });
}
