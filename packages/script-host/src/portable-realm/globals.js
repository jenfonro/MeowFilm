export const state = { nextId: 0, protocol: '', exportsObject: null, realm: undefined, observeScriptErrors: false, NodeHandle: null, MiniQuery: null, JsoupSelection: null, requestObject: null, makeResponse: null, makeBrowserResponse: null, guarded: null, hydrateValue: null, AsyncFunction: null };
const hostAsync = globalThis.__meowHost;
export const bridge = (operation, ...args) => hostAsync('bridge', [operation, ...args]);
export const native = globalThis.__meowNative;
export const hostSync = globalThis.__meowHostSync;
const nativeEncodings = new Set(['utf8','utf-8','utf16le','utf-16le','ucs2','ucs-2',
    'hex','base64','base64url','latin1','binary','ascii']);
export const nativeSetTimeout = globalThis.setTimeout;
export const nativeSetInterval = globalThis.setInterval;
export const nativeClearTimeout = globalThis.clearTimeout;
export const nativeClearInterval = globalThis.clearInterval;
for (const name of ['__meowNative','__meowHostSync','__meowHost','__meowHostArgs','__meowEmit',
    'setTimeout','setInterval','clearTimeout','clearInterval']) {
    delete globalThis[name];
  }
export const taskContext = globalThis.__meowTaskContext;
delete globalThis.__meowTaskContext;
export const parse = JSON.parse.bind(JSON);
export const stringify = JSON.stringify.bind(JSON);
export const apply = Reflect.apply;
export const reflectHas = Reflect.has;
export const HostFunction = Function;
export const HostProxy = Proxy;
export const HostPromise = Promise;
export const promiseResolve = Promise.resolve.bind(Promise);
export const promiseAllSettled = Promise.allSettled.bind(Promise);
export const promiseThen = Promise.prototype.then;
export const objectEntries = Object.entries;
export const objectKeys = Object.keys;
export const objectFromEntries = Object.fromEntries;
export const objectAssign = Object.assign;
export const objectCreate = Object.create;
export const objectDefineProperty = Object.defineProperty;
export const objectGetOwnPropertyDescriptor = Object.getOwnPropertyDescriptor;
export const objectGetOwnPropertyNames = Object.getOwnPropertyNames;
export const objectFreeze = Object.freeze;
export const isArray = Array.isArray;
export const arrayFrom = Array.from;
export const arrayMap = Function.prototype.call.bind(Array.prototype.map);
export const arrayFilter = Function.prototype.call.bind(Array.prototype.filter);
export const isView = ArrayBuffer.isView;
export const then = (promise, fulfilled, rejected) =>
    apply(promiseThen, promise, [fulfilled, rejected]);
export const pending = new Map();
export const pendingGet = pending.get.bind(pending), pendingSet = pending.set.bind(pending),
    pendingDelete = pending.delete.bind(pending), pendingEntries = pending.entries.bind(pending);
export const callbacks = new Map();
export const callbacksGet = callbacks.get.bind(callbacks), callbacksSet = callbacks.set.bind(callbacks),
    callbacksDelete = callbacks.delete.bind(callbacks), callbacksEntries = callbacks.entries.bind(callbacks);
export const trustedErrors = new WeakMap();
export const trustedGet = trustedErrors.get.bind(trustedErrors),
    trustedSet = trustedErrors.set.bind(trustedErrors),
    trustedHas = trustedErrors.has.bind(trustedErrors);
export const documentRoots = new Map();
export const documentRootsHas = documentRoots.has.bind(documentRoots),
    documentRootsGet = documentRoots.get.bind(documentRoots),
    documentRootsSet = documentRoots.set.bind(documentRoots),
    documentRootsDelete = documentRoots.delete.bind(documentRoots);
export const taskBindings = new Map();
export const taskBindingsGet = taskBindings.get.bind(taskBindings),
    taskBindingsSet = taskBindings.set.bind(taskBindings),
    taskBindingsDelete = taskBindings.delete.bind(taskBindings);
export const startupPromises = new Set();
export const startupPromisesAdd = startupPromises.add.bind(startupPromises),
    startupPromisesDelete = startupPromises.delete.bind(startupPromises),
    startupPromisesValues = startupPromises.values.bind(startupPromises);
export const error = code => {
    const value = new Error(code);
    value.code = code;
    value.name = code === 'CANCELLED' ? 'AbortError' : 'Error';
    trustedSet(value, code);
    return value;
  };
export const errorCode = value => {
    const trusted = trustedGet(value);
    if (trusted) return trusted;
    try {
      return value && (value.name === 'InternalError' && /stack overflow/i.test(value.message) ||
        value.name === 'RangeError' && value.message === 'Maximum call stack size exceeded')
        ? 'RESOURCE_LIMIT' : 'SCRIPT_EXCEPTION';
    } catch (_) { return 'SCRIPT_EXCEPTION'; }
  };
export const reportError = (taskId, failure) => {
    if (!state.observeScriptErrors || trustedHas(failure)) return;
    try {
      const message = typeof failure?.message === 'string' ? failure.message : String(failure ?? '');
      const name = typeof failure?.name === 'string' ? failure.name : '';
      const stack = typeof failure?.stack === 'string' ? failure.stack : '';
      const code = typeof failure?.code === 'string' ? failure.code : errorCode(failure);
      bridge('scriptError', taskId, { code, name, message, stack }).catch(() => {});
    } catch (_) {}
  };
export const transfer = (value, result = false) => {
    if (value === undefined || value === null) return null;
    if (typeof value !== 'object') {
      if (result && typeof value === 'bigint') throw error('SCRIPT_EXCEPTION');
      return value;
    }
    if (value instanceof Uint8Array && value.constructor === Uint8Array) return value;
    if (value instanceof ArrayBuffer) return new Uint8Array(value);
    if (isView(value)) return new Uint8Array(value.buffer, value.byteOffset, value.byteLength);
    const seen = new Set(), frames = [];
    const visit = (input, depth) => {
      if (depth > 64) throw error('INVALID_ARGUMENT');
      if (result && input instanceof state.NodeHandle) {
        return { __meowMarkup:input.outerHTML, __meowNodeType:input.nodeType };
      }
      if (input === undefined || input === null) return null;
      if (input instanceof ArrayBuffer) return new Uint8Array(input);
      if (isView(input)) {
        return new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
      }
      if (typeof input !== 'object') {
        if (result && typeof input === 'bigint') throw error('SCRIPT_EXCEPTION');
        return input;
      }
      if (seen.has(input)) throw error(result ? 'SCRIPT_EXCEPTION' : 'INVALID_ARGUMENT');
      const values = result && input instanceof state.MiniQuery ? input.toArray()
        : result && input instanceof state.JsoupSelection ? input.__values : input;
      const array = isArray(values);
      const output = array ? new Array(values.length) : objectCreate(null);
      seen.add(input);
      frames.push({ input, values, output, array, depth, index:0,
        entries:array ? null : objectEntries(values), length:array ? values.length : 0 });
      return output;
    };
    const output = visit(value, 0);
    while (frames.length) {
      const frame = frames[frames.length - 1];
      if (frame.index === (frame.array ? frame.length : frame.entries.length)) {
        seen.delete(frame.input); frames.pop(); continue;
      }
      const index = frame.index++;
      if (frame.array && !(index in frame.values)) continue;
      const [key, child] = frame.array ? [index, frame.values[index]] : frame.entries[index];
      if (!frame.array && (child === undefined || result && typeof child === 'function')) continue;
      frame.output[key] = visit(child, frame.depth + 1);
    }
    return output;
  };
export const call = (operation, ...args) => {
    try {
      if (operation === 'util') {
        const [kind, values] = args;
        if (kind !== 'encode' && kind !== 'decode') return native(kind, values);
        const encoding = String(values?.[1] ?? 'utf8').toLowerCase();
        return nativeEncodings.has(encoding) ? native(kind, values)
          : hostSync('source.utility', [kind, values]);
      }
      const values = arrayMap(args, value => transfer(value));
      return operation === 'sync' ? hostSync('bridge', [operation, ...values])
        : bridge(operation, ...values);
    }
    catch (failure) { throw error(failure?.code || 'SCRIPT_EXCEPTION'); }
  };
export const size = value => {
    if (!Number.isSafeInteger(value) || value < 0) throw error('INVALID_ARGUMENT');
    return value;
  };
export const assertTask = taskId => {
    if (taskId !== taskContext()) throw error('STALE_SESSION');
  };
export const sync = (taskId, name, input = {}) => {
    assertTask(taskId);
    const entries = arrayFilter(objectEntries(input), ([, value]) => value !== undefined);
    return call('sync', taskId, name, arrayMap(entries, ([key]) => key),
      ...arrayMap(entries, ([, value]) => value));
  };
export const runTask = (taskId, body) => {
    const previous = taskContext();
    taskContext(taskId);
    try { return body(); }
    finally { taskContext(previous); }
  };
export const capability = (taskId, name, input = {}) => {
    const promise = new HostPromise((resolve, reject) => {
      const id = ++state.nextId;
      pendingSet(id, { resolve, reject, taskId });
      try {
        assertTask(taskId);
        if (name === 'bridge.call') {
          call('capability', taskId, id, name, input.name, ...input.args);
        } else {
          const entries = arrayFilter(objectEntries(input), ([, value]) => value !== undefined);
          call('capability', taskId, id, name, arrayMap(entries, ([key]) => key),
            ...arrayMap(entries, ([, value]) => value));
        }
      }
      catch (failure) { pendingDelete(id); reject(failure); }
    });
    if (taskId === 0) {
      startupPromisesAdd(promise);
      then(promise, () => startupPromisesDelete(promise),
        () => startupPromisesDelete(promise));
    }
    return promise;
  };
export const timer = (fn, delay, repeat, args) => {
    if (typeof fn !== 'function') throw error('INVALID_ARGUMENT');
    const id = ++state.nextId;
    const taskId = taskContext();
    const run = () => state.realm.callback(id);
    const handle = (repeat ? nativeSetInterval : nativeSetTimeout)(run, delay || 0);
    callbacksSet(id, { fn, repeat, args, taskId, handle });
    return id;
  };
export const clearTimer = id => {
    const item = callbacksGet(id);
    if (!item) return;
    (item.repeat ? nativeClearInterval : nativeClearTimeout)(item.handle);
    callbacksDelete(id);
  };
globalThis.setTimeout = (fn, delay, ...args) => timer(fn, delay, false, args);
globalThis.setInterval = (fn, delay, ...args) => timer(fn, delay, true, args);
globalThis.clearTimeout = globalThis.clearInterval = clearTimer;
globalThis.queueMicrotask = fn => then(promiseResolve(), fn);
globalThis.console = objectFreeze(objectFromEntries(
    arrayMap(['log','info','warn','error','debug','trace','group','groupCollapsed','groupEnd','clear','table','dir',
      'time','timeEnd','timeLog','assert','count','countReset'], name => [name, () => {}]),
  ));
