import { installModuleLoader } from "./module-loader.js";
import { installBuiltins } from "./builtins.js";
import { installGlobals } from "./globals.js";
import * as events from 'node:events';
import * as buffer from 'node:buffer';
import { fault, requireValue } from '../errors.js';
import * as web from 'node:stream/web';
import { createRequire } from 'node:module';
import { readFileSync, realpathSync, lstatSync } from 'node:fs';
import { dirname, extname, isAbsolute, relative, resolve, sep, posix } from 'node:path';
import { PrivateVolume, inside } from '../private-volume.js';
import { NativeResources } from '../cat-resources.js';
import { afterCloseDispatch, closeResource, guardDetachedEmitter, ignoreError } from '../resource-close.js';


const require = createRequire(import.meta.url);
const ignoredCleanupError = error =>
  ['ERR_INVALID_STATE', 'ERR_STREAM_DESTROYED', 'ERR_STREAM_PREMATURE_CLOSE',
    'NETWORK_ERROR', 'ERR_CANCELED', 'CANCELLED']
    .includes(error?.code) || error?.name === 'AbortError';
const moduleNotFound = specifier =>
  Object.assign(new Error(`Cannot find module '${specifier}'`), { code: 'MODULE_NOT_FOUND' });
const packageNameFor = specifier => {
  const parts = specifier.split('/');
  if (!(parts.length >= (specifier.startsWith('@') ? 2 : 1) &&
    parts.every(part => part.length > 0 && part !== '.' && part !== '..') &&
    !/[\u0000-\u001f\u007f]/.test(specifier))) throw moduleNotFound(specifier);
  return parts.slice(0, specifier.startsWith('@') ? 2 : 1).join('/');
};

const readableLocked = Object.getOwnPropertyDescriptor(web.ReadableStream.prototype, 'locked').get;
const writableLocked = Object.getOwnPropertyDescriptor(web.WritableStream.prototype, 'locked').get;
const signalAborted = Object.getOwnPropertyDescriptor(AbortSignal.prototype, 'aborted').get;

function webPipeOptions(options) {
  if (options != null && !['object', 'function'].includes(typeof options))
    throw Object.assign(new TypeError('Invalid pipe options'), { code: 'ERR_INVALID_ARG_TYPE' });
  const preventAbort = options?.preventAbort, preventCancel = options?.preventCancel;
  const preventClose = options?.preventClose, signal = options?.signal;
  if (signal !== undefined) signalAborted.call(signal);
  return { preventAbort: Boolean(preventAbort), preventCancel: Boolean(preventCancel),
    preventClose: Boolean(preventClose), signal };
}

function closeWebResource(role, value) {
  try {
    if (role === 'readableWeb') {
      if (value.locked) throw fault('SCRIPT_CLEANUP');
      return closeWebResource('reader',
        web.ReadableStream.prototype.getReader.call(value));
    }
    if (role === 'writableWeb') {
      if (value.locked) throw fault('SCRIPT_CLEANUP');
      return closeWebResource('writer',
        web.WritableStream.prototype.getWriter.call(value));
    }
    if (['transformWeb', 'compressionWeb', 'decompressionWeb',
      'textEncoderStream', 'textDecoderStream'].includes(role))
      return Promise.allSettled([closeWebResource('readableWeb', value.readable),
        closeWebResource('writableWeb', value.writable)]).then(results => {
        const failed = results.find(result => result.status === 'rejected');
        if (failed) throw failed.reason;
      });
  } catch (error) { return ignoredCleanupError(error) ? Promise.resolve() : Promise.reject(error); }
  const reason = fault('CANCELLED');
  const tasks = [];
  let failure;
  const valueRef = new WeakRef(value);
  // Cancelling an already errored stream replays its stored operation failure.
  // Observe that exact terminal error before releasing the lock; a new failure
  // from the underlying cancel/abort implementation must still fail cleanup.
  const terminal = { error: null };
  if (['reader', 'writer'].includes(role) && value.closed?.then)
    Promise.resolve(value.closed).then(() => {}, error => { terminal.error = error; });
  const failed = error => {
    if (error !== terminal.error && !ignoredCleanupError(error)) failure ??= error;
  };
  const releaseLock = () => {
    const target = valueRef.deref();
    if (!target) return true;
    try {
      target.releaseLock?.();
      return true;
    } catch (error) {
      failed(error);
      return false;
    }
  };
  let released = false;
  const releaseOnce = () => { if (!released) released = releaseLock(); };
  const attempt = (operation, release = false) => {
    let task;
    try { task = operation(); } catch (error) {
      failed(error);
      if (release) releaseOnce();
      return;
    }
    tasks.push(Promise.resolve(task).then(
      () => { if (release) releaseOnce(); },
      error => { failed(error); if (release) releaseOnce(); },
    ));
  };
  if (role === 'reader') {
    attempt(() => value.cancel(reason), true);
    releaseOnce();
  } else if (role === 'writer') {
    attempt(() => value.abort(reason), true);
    releaseOnce();
  } else if (role === 'iterator' && typeof value.return === 'function') {
    attempt(() => value.return());
  }
  return Promise.all(tasks).then(() => {
    if (failure) throw failure;
  });
}
/** Native Node values stay in the Cat Worker. Only resources with a real
 * lifecycle are registered; ordinary values and keys use Node ownership. */
export class NodeCapabilities {
  constructor(session, services, dataRoot) {
    this.session = session;
    this.services = services;
    this.volume = new PrivateVolume(dataRoot, session.installationId,
      undefined, session.revision.source,
      () => session.scope(), session.limits.cleanupTimeoutMs, () => session.resourceScope());
    this.sources = new Map();
    this.networkResources = new Set();
    this.networkHosts = new WeakMap();
    this.streams = new NativeResources();
    this.webResources = new NativeResources();
    this.webPipes = new Map();
    this.webPipeAbort = new AbortController();
    this.webTees = new WeakMap();
    this.webTeeBranches = new WeakMap();
    this.webObserved = new WeakSet();
    this.bodyObserved = new WeakSet();
    this.blobObserved = new WeakSet();
    this.resourceCleanup = new NativeResources();
    this.emitters = new WeakSet();
    this.completionCallbacks = new WeakSet();
    this.failure = null;
    installBuiltins.call(this);
  }

  ownerScope() { return this.session.resourceScope(); }

  nativeCall(method, receiver, args) {
    this.ownerScope().assertOpen();
    if (typeof args.at(-1) !== 'function') return Reflect.apply(method, receiver, args);
    const callback = this.completionCallback(args.pop()), session = this.session;
    let complete;
    const settled = new Promise(resolve => { complete = resolve; });
    session.trackAdapter(settled);
    args.push(function(...values) {
      try { return Reflect.apply(callback, this, values); }
      finally { complete(); }
    });
    try { return Reflect.apply(method, receiver, args); }
    catch (error) { complete(); throw error; }
  }

  completionCallback(callback) {
    if (this.completionCallbacks.has(callback)) return callback;
    const owner = new WeakRef(this), scope = this.session.scope();
    const completion = function(...args) {
      const node = owner.deref(), session = node?.session;
      if (!session) return;
      if (session.live || session.isCleanupScope?.(scope))
        return session.runCallback(callback, this, args, scope);
      // Like terminal event listeners, native completions must settle existing
      // I/O during stop, without inheriting a stop hook's permission scope.
      try {
        const invoke = () => Reflect.apply(callback, this, args);
        const result = session.contextScope
          ? session.contextScope.run(scope ?? session.root, invoke) : invoke();
        if (result?.then) Promise.resolve(result).catch(error => { node.failure ??= error || fault('SERVICE_ERROR'); });
        return result;
      } catch (error) { node.failure ??= error || fault('SERVICE_ERROR'); }
    };
    this.completionCallbacks.add(completion);
    return completion;
  }

  /** Keep actual EventEmitter registration/removal semantics, while attributing
   * user callbacks (including rejected async handlers) to their request. */
  observeEmitter(emitter) {
    if (!emitter || this.emitters.has(emitter) || typeof emitter.on !== 'function') return emitter;
    this.emitters.add(emitter);
    const owner = new WeakRef(this);
    const add = emitter.on, prepend = emitter.prependListener ?? add;
    const guestListeners = new WeakSet();
    const remove = emitter.removeListener;
    const register = (event, callback, once, first) => {
      requireValue(typeof callback === 'function', 'INVALID_ARGUMENT');
      const session = owner.deref()?.session;
      const scope = session?.scope();
      function listener(...args) {
        if (once) this.removeListener(event, listener);
        const node = owner.deref(), session = node?.session;
        if (!session) return;
        if (!session.live && !session.isCleanupScope?.(scope)) {
          // Native completion listeners are also attached during shutdown.
          // Terminal dispatch must finish before ownership is released.
          if (['close', 'finish', 'end', 'error'].includes(event)) {
            try {
              // A terminal listener may settle existing I/O, but must not
              // inherit a stop hook's scope and revive ordinary background work.
              const invoke = () => Reflect.apply(callback, this, args);
              const result = session.contextScope
                ? session.contextScope.run(scope ?? session.root, invoke) : invoke();
              if (result?.then) Promise.resolve(result).catch(error => { node.failure ??= error || fault('SERVICE_ERROR'); });
              return result;
            } catch (error) { node.failure ??= error || fault('SERVICE_ERROR'); }
          }
          return;
        }
        const inbound = node.services?.requestScope?.(args[0]);
        return session.runCallback(callback, this, args, inbound ?? scope);
      }
      listener.listener = callback;
      guestListeners.add(listener);
      (first ? prepend : add).call(emitter, event, listener);
      return emitter;
    };
    emitter.on = emitter.addListener = (event, fn) => register(event, fn, false, false);
    emitter.once = (event, fn) => register(event, fn, true, false);
    emitter.prependListener = (event, fn) => register(event, fn, false, true);
    emitter.prependOnceListener = (event, fn) => register(event, fn, true, true);
    // Writable, Socket and HTTP OutgoingMessage deliver these callbacks
    // directly, not through their finish/error EventEmitter listeners.
    for (const name of ['write', 'end']) {
      const method = emitter[name];
      if (typeof method !== 'function') continue;
      emitter[name] = function(...args) {
        const index = name === 'end' && typeof args[0] === 'function' ? 0
          : typeof args[1] === 'function' ? 1 : 2;
        const node = owner.deref();
        const host = node?.networkHosts.get(this);
        if (host) node.services.assertDirectConnection(host);
        if (node && typeof args[index] === 'function')
          args[index] = node.completionCallback(args[index]);
        return Reflect.apply(method, this, args);
      };
    }
    emitter.removeAllListeners = function(event) {
      const names = arguments.length ? [event] :
        [...this.eventNames().filter(name => name !== 'removeListener'), 'removeListener'];
      for (const name of names)
        for (const listener of this.rawListeners(name).reverse())
          if (guestListeners.has(listener)) remove.call(this, name, listener);
      return this;
    };
    if (typeof emitter.pipe === 'function' && typeof emitter.unpipe === 'function') {
      const pipe = emitter.pipe, unpipe = emitter.unpipe, connections = new Map();
      emitter.pipe = function(destination, options) {
        const release = () => {
          this.off('close', closed); this.off('end', release);
          destination.off('close', release); destination.off('finish', release);
          destination.off('unpipe', unpiped);
          connections.delete(destination);
        };
        const closed = () => {
          if (!this.readableEnded && !destination.destroyed)
            destination.destroy(Object.assign(new Error('Premature close'),
              { code: 'ERR_STREAM_PREMATURE_CLOSE' }));
          release();
        };
        const unpiped = source => { if (source === this) release(); };
        connections.get(destination)?.();
        connections.set(destination, release);
        add.call(this, 'close', closed); add.call(this, 'end', release);
        events.EventEmitter.prototype.on.call(destination, 'close', release);
        events.EventEmitter.prototype.on.call(destination, 'finish', release);
        events.EventEmitter.prototype.on.call(destination, 'unpipe', unpiped);
        try { return pipe.call(this, destination, options); }
        catch (error) { release(); throw error; }
      };
      emitter.unpipe = function(destination) {
        const result = unpipe.call(this, destination);
        if (destination) connections.get(destination)?.();
        else for (const release of [...connections.values()]) release();
        return result;
      };
    }
    return emitter;
  }

  ownResource(resource, bucket) {
    if (!resource || this.resourceCleanup.has(resource)) return resource;
    this.ownerScope().assertOpen();
    bucket.add(resource);
    const cleanups = this.resourceCleanup;
    const owner = new WeakRef(this);
    const reference = new WeakRef(resource);
    let detach, detachClosed, active = true, stopping = false;
    const stop = () => {
      if (stopping) return;
      stopping = true;
      const value = reference.deref();
      if (value && !value.destroyed) value.destroy();
    };
    const release = () => {
      if (!active) return;
      active = false;
      let failure;
      const resource = reference.deref();
      try { detachClosed?.(); } catch (error) { failure ??= error; }
      detachClosed = null;
      try { resource?.off('error', ignoreError); } catch (error) { failure ??= error; }
      try { detach?.(); } catch (error) { failure ??= error; }
      detach = null;
      if (resource) { bucket.delete(resource); cleanups.delete(resource); }
      if (failure) { const node = owner.deref(); if (node) node.failure ??= failure; }
    };
    release.stop = stop;
    cleanups.set(resource, release, release);
    try {
      resource.on('error', ignoreError);
      // Run retirement after all terminal listeners, even when script code
      // removes listeners. The dispatch adapter also holds only a WeakRef.
      detachClosed = afterCloseDispatch(resource, release);
      detach = this.ownerScope().add(() => {
        try { stop(); } catch (error) { this.failure ??= error; }
      });
      this.observeEmitter(resource);
      if (resource.closed) release();
    } catch (error) {
      try { stop(); } catch {}
      release();
      if (!resource.closed) guardDetachedEmitter(resource);
      throw error;
    }
    return resource;
  }
  ownNetwork(value, host) {
    if (value && host) this.networkHosts.set(value, host);
    return this.ownResource(value, this.networkResources);
  }
  ownStream(value) { return this.ownResource(value, this.streams); }

  ownCryptoStream(value, terminal) {
    this.ownStream(value);
    const finish = value[terminal], owner = this;
    value[terminal] = function(...input) {
      const result = finish.apply(this, input);
      owner.resourceCleanup.get(this)?.();
      return result;
    };
    if (typeof value.copy === 'function') {
      const copy = value.copy;
      value.copy = function(...input) {
        return owner.ownCryptoStream(copy.apply(this, input), terminal);
      };
    }
    return value;
  }

  ownBlob(value) {
    if (!value || this.blobObserved.has(value)) return value;
    this.blobObserved.add(value);
    const owner = new WeakRef(this), slice = value.slice, stream = value.stream;
    value.slice = function(...args) {
      const result = slice.apply(this, args);
      return owner.deref()?.ownBlob(result) ?? result;
    };
    value.stream = function(...args) {
      const result = stream.apply(this, args);
      return owner.deref()?.ownWeb(result, 'readableWeb') ?? result;
    };
    return value;
  }

  ownBody(value) {
    if (!value || this.bodyObserved.has(value)) return value;
    this.bodyObserved.add(value);
    if (value.body) this.ownWeb(value.body, 'readableWeb');
    const owner = new WeakRef(this), clone = value.clone;
    value.clone = function(...args) {
      const previous = this.body;
      const result = clone.apply(this, args), node = owner.deref();
      if (previous && previous !== this.body) node?.webResources.delete(previous);
      if (this.body) node?.ownWeb(this.body, 'readableWeb');
      return node?.ownBody(result) ?? result;
    };
    for (const name of ['arrayBuffer', 'bytes', 'text', 'json', 'blob', 'formData']) {
      if (typeof value[name] !== 'function') continue;
      const method = value[name];
      value[name] = function(...args) {
        const body = this.body;
        return method.apply(this, args).then(result => {
          const node = owner.deref();
          if (body) node?.forgetWeb(body);
          if (name === 'blob') return node?.ownBlob(result) ?? result;
          if (name === 'formData')
            for (const part of result.values()) if (part instanceof buffer.Blob) node?.ownBlob(part);
          return result;
        }, error => {
          if (body) owner.deref()?.forgetWeb(body);
          throw error;
        });
      };
    }
    return value;
  }

  forgetWeb(value) {
    // Native tee keeps its internal reader locked even after termination.
    // Only the branches' real cleanup may retire that reader's ownership.
    if (!this.webTees.has(value)) this.webResources.delete(value);
  }

  ownWebTee(source, branches) {
    this.webTees.set(source, branches.map(branch => {
      const state = { reference: new WeakRef(branch), pending: new Set() };
      this.webTeeBranches.set(branch, state);
      this.ownWeb(branch, 'readableWeb');
      return state;
    }));
    this.webResources.set(source, 'readableWeb');
  }

  trackTeeTask(value, task) {
    const branch = this.webTeeBranches.get(value);
    if (!branch) return;
    // closed/releaseLock and a repeated cancel can finish before the original
    // cancel does. Observe its settlement without replacing its public result;
    // cleanup calls still propagate their own errors through closeWeb.
    const pending = Promise.resolve(task).then(ignoreError, ignoreError);
    branch.pending.add(pending);
    pending.then(() => branch.pending.delete(pending));
  }

  ownWeb(value, role) {
    if (!value || this.webResources.has(value)) return value;
    this.ownerScope().assertOpen();
    this.webResources.set(value, role);
    if (this.webObserved.has(value)) return value;
    this.webObserved.add(value);
    const owner = new WeakRef(this);
    const reference = new WeakRef(value);
    const forget = () => {
      const value = reference.deref();
      if (value) owner.deref()?.forgetWeb(value);
    };
    if (['reader', 'writer'].includes(role)) {
      const release = value.releaseLock;
      value.releaseLock = function(...args) {
        const result = release.apply(this, args); forget(); return result;
      };
      // A locked but closed stream still needs its reader/writer released on stop.
      value.closed?.catch(() => {});
    }
    for (const [key, resultRole] of [['getReader', 'reader'], ['getWriter', 'writer']]) {
      if (typeof value[key] !== 'function') continue;
      const method = value[key];
      value[key] = function(...args) {
        const node = owner.deref();
        const result = method.apply(this, args);
        const branch = node?.webTeeBranches.get(this);
        if (branch) node.webTeeBranches.set(result, branch);
        result.closed.then(forget, forget);
        return node ? node.ownWeb(result, resultRole) : result;
      };
    }
    for (const key of ['cancel', 'abort', 'close', 'return']) if (typeof value[key] === 'function') {
      const method = value[key];
      value[key] = function(...args) {
        const result = method.apply(this, args);
        owner.deref()?.trackTeeTask(this, result);
        if (!['reader', 'writer'].includes(role)) Promise.resolve(result).then(forget, () => {});
        return result;
      };
    }
    if (typeof value.pipeTo === 'function') {
      value.pipeTo = function(destination, options) {
        try {
          readableLocked.call(this); writableLocked.call(destination);
          return owner.deref().pipeWeb(this, destination, webPipeOptions(options));
        } catch (error) { return Promise.reject(error); }
      };
      value.pipeThrough = function(transform, options) {
        readableLocked.call(this);
        const readable = transform?.readable;
        readableLocked.call(readable);
        const writable = transform?.writable;
        writableLocked.call(writable);
        const settings = webPipeOptions(options);
        if (readableLocked.call(this) || writableLocked.call(writable))
          throw Object.assign(new TypeError('The stream is locked'), { code: 'ERR_INVALID_STATE' });
        const node = owner.deref();
        node.pipeWeb(this, writable, settings).catch(() => {});
        return node.ownWeb(readable, 'readableWeb');
      };
    }
    for (const key of ['tee', 'values']) {
      if (typeof value[key] !== 'function') continue;
      const method = value[key];
      value[key] = function(...args) {
        const result = method.apply(this, args), node = owner.deref();
        if (key === 'tee') {
          node?.ownWebTee(this, result);
        } else {
          const branch = node?.webTeeBranches.get(this);
          if (branch) node.webTeeBranches.set(result, branch);
          node?.ownWeb(result, 'iterator');
          const next = result.next, finish = result.return;
          result.next = async (...args) => {
            const step = await next.apply(result, args);
            if (step.done) { forget(); node?.webResources.delete(result); }
            return step;
          };
          result.return = async (...args) => {
            try { return await finish.apply(result, args); }
            finally { forget(); node?.webResources.delete(result); }
          };
        }
        return result;
      };
    }
    if (role === 'readableWeb') value[Symbol.asyncIterator] = value.values;
    if (value.readable) this.ownWeb(value.readable, 'readableWeb');
    if (value.writable) this.ownWeb(value.writable, 'writableWeb');
    if (value.readable || value.writable) this.webResources.delete(value);
    return value;
  }

  pipeWeb(source, destination, options) {
    this.ownerScope().assertOpen();
    if (this.webPipeAbort.signal.aborted) throw this.webPipeAbort.signal.reason;
    const signal = AbortSignal.any([this.ownerScope().signal, this.webPipeAbort.signal,
      ...(options.signal === undefined ? [] : [options.signal])]);
    this.ownWeb(source, 'readableWeb');
    this.ownWeb(destination, 'writableWeb');
    const task = web.ReadableStream.prototype.pipeTo.call(source, destination, { ...options, signal });
    this.trackTeeTask(source, task);
    this.webPipes.set(task, signal);
    task.then(() => {
      this.webPipes.delete(task);
      this.forgetWeb(source);
      if (!options.preventClose) this.webResources.delete(destination);
    }, error => {
      this.webPipes.delete(task);
      if (this.webPipeAbort.signal.aborted && error !== signal.reason && !ignoredCleanupError(error))
        this.failure ??= error;
    });
    return task;
  }

  async closeWeb() {
    this.webPipeAbort.abort(fault('CANCELLED'));
    const locked = [...this.webResources].filter(([, role]) =>
      ['reader', 'writer', 'iterator'].includes(role));
    const closing = new Map();
    const close = (resource, role) => {
      if (closing.has(resource)) return closing.get(resource);
      const tee = this.webTees.get(resource);
      const task = tee ? Promise.allSettled(tee.map(async branch => {
        const value = branch.reference.deref();
        // Start every unlocked leaf before waiting: native branch cancellation
        // waits for its sibling. Recheck locked leaves after their tracked
        // reader/iterator/pipe tasks settle; an unowned lock still fails cleanup.
        const cleanup = value && (!readableLocked.call(value) || this.webTees.has(value))
          ? close(value, 'readableWeb') : null;
        const results = await Promise.allSettled([...branch.pending, ...(cleanup ? [cleanup] : [])]);
        const failed = results.find(result => result.status === 'rejected');
        if (failed) throw failed.reason;
        if (value && !cleanup) await close(value, 'readableWeb');
      })).then(results => {
        const failed = results.find(result => result.status === 'rejected');
        if (failed) throw failed.reason;
      }) : closeWebResource(role, resource);
      const result = task.then(() => {
        this.webResources.delete(resource);
        if (tee) this.webTees.delete(resource);
      });
      this.trackTeeTask(resource, result);
      closing.set(resource, result);
      return result;
    };
    const tasks = [...this.webPipes].map(([task, signal]) => task.catch(error => {
      if (error !== signal.reason && !ignoredCleanupError(error)) throw error;
    }));
    tasks.push(...locked.map(([resource, role]) => close(resource, role)));
    tasks.push(...[...this.webResources].filter(([resource]) => this.webTees.has(resource))
      .map(([resource, role]) => close(resource, role)));
    const results = await Promise.allSettled(tasks);
    const remaining = await Promise.allSettled([...this.webResources]
      .filter(([, role]) => !['reader', 'writer', 'iterator'].includes(role))
      .map(([resource, role]) => close(resource, role)));
    const failed = [...results, ...remaining].find(result => result.status === 'rejected');
    if (failed) throw failed.reason;
  }

  close() {
    if (this.closing) return this.closing;
    this.closing = this.closeOwned();
    this.closing.catch(() => {});
    return this.closing;
  }
  async closeOwned() {
    let failure = this.failure;
    for (const [timer, clear] of this.session.timers) {
      try { clear(timer); } catch (error) { failure ??= error; }
    }
    this.session.timers.clear();
    for (const [channel, subscriptions] of this.subscriptions)
      for (const { listener } of subscriptions) {
        try { channel.unsubscribe(listener); } catch (error) { failure ??= error; }
      }
    this.subscriptions.clear();
    for (const [channel, stores] of this.channelStores)
      for (const store of stores) {
        try { channel.unbindStore(store); } catch (error) { failure ??= error; }
      }
    this.channelStores.clear();
    const tasks = [...this.resourceCleanup.keys()].map(resource => closeResource(resource, {
      stop: () => this.resourceCleanup.get(resource)?.stop(),
      release: () => this.resourceCleanup.get(resource)?.(),
      timeoutMs: this.session.limits.cleanupTimeoutMs,
      closed: value => {
        if (!value.closed) return false;
        if (!this.resourceCleanup.has(value)) return true;
        // Node marks closed before dispatch. Only an explicitly silent native
        // stream has no forthcoming close event to wait for.
        const readable = value._readableState, writable = value._writableState;
        return Boolean((readable || writable) && !readable?.emitClose && !writable?.emitClose);
      },
    }).then(result => { if (result.error) throw result.error; }));
    tasks.push(this.services.close(), this.volume.close());
    tasks.push(this.closeWeb());
    let timer;
    const results = await Promise.race([Promise.allSettled(tasks), new Promise(resolve => {
      timer = setTimeout(() => resolve(null), this.session.limits.cleanupTimeoutMs);
    })]);
    clearTimeout(timer);
    if (!results) failure ??= fault('TIMEOUT');
    else for (const result of results) if (result.status === 'rejected') failure ??= result.reason;
    failure ??= this.failure;
    this.sources.clear();
    this.process.removeAllListeners();
    this.builtins = Object.create(null);
    if (failure) throw failure;
  }
}

installModuleLoader(NodeCapabilities);
installGlobals(NodeCapabilities);
