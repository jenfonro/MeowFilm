import * as net from 'node:net';
import * as tls from 'node:tls';
import stream from 'node:stream';
import * as events from 'node:events';
import * as timers from 'node:timers';
import { fault, requireValue } from '../errors.js';

export function installGlobals(NodeCapabilities) {
  Object.defineProperties(NodeCapabilities.prototype, {
    timerModule: { value: function() {
      const active = this.session.timers, states = new WeakMap();
      const schedule = (name, fn, delay, args) => {
        this.ownerScope().assertOpen();
        requireValue(typeof fn === 'function', 'INVALID_ARGUMENT');
        const session = this.session, scope = session.scope();
        let timer;
        const callback = () => { if (name !== 'setInterval') active.delete(timer); session.runCallback(fn, timer, args, scope); };
        timer = name === 'setImmediate' ? timers.setImmediate(callback) : timers[name](callback, delay);
        const nativeClear = name === 'setImmediate' ? timers.clearImmediate : timers.clearTimeout;
        const state = { cancelled: false };
        const cancel = () => { state.cancelled = true; nativeClear(timer); active.delete(timer); };
        state.cancel = cancel; states.set(timer, state);
        if (typeof timer.refresh === 'function') {
          const refresh = timer.refresh, owner = this;
          Object.defineProperty(timer, 'refresh', { configurable: true, writable: true, value() {
            owner.ownerScope().assertOpen(); const result = refresh.call(this), state = states.get(this);
            if (state && !state.cancelled) active.set(this, state.cancel); return result;
          } });
        }
        for (const name of ['close', Symbol.dispose]) { const method = timer[name]; if (typeof method !== 'function') continue;
          Object.defineProperty(timer, name, { configurable: true, writable: true, value() { const result = method.call(this), state = states.get(this); if (state) { state.cancelled = true; active.delete(this); } return result; } }); }
        active.set(timer, cancel); return timer;
      };
      const clear = value => { const state = value && typeof value === 'object' ? states.get(value) : null;
        if (state) { state.cancel(); return; }
        const entry = active.has(value) ? value : [...active.keys()].find(timer => Number(timer) === value);
        if (entry) { active.get(entry)(entry); active.delete(entry); }
      };
      return { setTimeout: (fn, delay, ...args) => schedule('setTimeout', fn, delay, args), setInterval: (fn, delay, ...args) => schedule('setInterval', fn, delay, args), setImmediate: (fn, ...args) => schedule('setImmediate', fn, 0, args), clearTimeout: clear, clearInterval: clear, clearImmediate: clear };
    } },
    promiseTimers: { value: function() {
      const wait = (name, delay, value, options = {}) => new Promise((resolve, reject) => {
        let timer;
        const finish = (callback, value) => { this.timers.clearTimeout(timer); options.signal?.removeEventListener('abort', abort); callback(value); };
        const abort = () => finish(reject, options.signal.reason ?? fault('CANCELLED'));
        timer = name === 'setImmediate' ? this.timers.setImmediate(() => finish(resolve, value)) : this.timers.setTimeout(() => finish(resolve, value), delay);
        if (options.ref === false) timer.unref();
        if (options.signal?.aborted) abort(); else options.signal?.addEventListener('abort', abort, { once: true });
      });
      return { setTimeout: (ms, value, options) => wait('setTimeout', ms, value, options), setImmediate: (value, options) => wait('setImmediate', 0, value, options) };
    } },
    processModule: { value: function() {
      const projected = new events.EventEmitter();
      Object.defineProperty(projected, Symbol.toStringTag, { value: 'process' });
      Object.assign(projected, { env: {}, argv: ['node', '/source.js'], execArgv: [], version: process.version, versions: { ...process.versions }, platform: process.platform, arch: process.arch, pid: process.pid, ppid: process.ppid, exitCode: 0, title: 'script', cwd: () => '/', execPath: '/node', getuid: () => 0, chdir: () => { throw fault('PERMISSION_DENIED'); }, exit: () => { throw fault('PERMISSION_DENIED'); }, binding: () => { throw fault('PERMISSION_DENIED'); }, memoryUsage: process.memoryUsage.bind(process), cpuUsage: process.cpuUsage.bind(process), uptime: process.uptime.bind(process), hrtime: process.hrtime.bind(process), nextTick: (fn, ...args) => { const session = this.session, scope = session.scope(); process.nextTick(() => session.runCallback(fn, undefined, args, scope)); }, emitWarning: warning => projected.emit('warning', typeof warning === 'string' ? new Error(warning) : warning), _rawDebug: () => {} });
      projected.hrtime.bigint = process.hrtime.bigint.bind(process.hrtime); projected.memoryUsage.rss = process.memoryUsage.rss.bind(process.memoryUsage);
      projected.stdin = new stream.Readable({ read() { this.push(null); } }); projected.stdout = new stream.Writable({ write(_chunk, _encoding, done) { done(); } }); projected.stderr = new stream.Writable({ write(_chunk, _encoding, done) { done(); } });
      for (const [index, value] of [projected.stdin, projected.stdout, projected.stderr].entries()) { Object.assign(value, { fd: index, isTTY: false, ref() { return this; }, unref() { return this; } }); this.ownStream(value); }
      return this.observeEmitter(projected);
    } },
    netFacade: { value: function(native) {
      const connect = (...args) => { let options;
        if (args[0] && typeof args[0] === 'object') options = { ...args.shift() };
        else { options = { port: args.shift(), host: typeof args[0] === 'string' ? args.shift() : 'localhost' }; if (native === tls && args[0] && typeof args[0] === 'object') Object.assign(options, args.shift()); }
        requireValue(!options.path && options.socketPath === undefined && options.fd === undefined && !options.socket && !options.createConnection && !options.lookup && Number.isInteger(Number(options.port)), 'PERMISSION_DENIED');
        const mapped = this.services.connection(options, native === tls), clean = { ...(native === tls ? this.services.tlsOptions(options, { client: true, local: mapped.meowLocal }) : {}), host: mapped.host, port: mapped.port, ...(mapped.lookup ? { lookup: mapped.lookup } : {}) };
        const callback = typeof args.at(-1) === 'function' ? args.pop() : null, socket = native === tls ? tls.connect(clean, ...args) : net.connect(clean, ...args);
        this.ownNetwork(socket, options.host ?? options.hostname ?? 'localhost'); if (callback) socket.once(native === tls ? 'secureConnect' : 'connect', callback); return socket;
      };
      const createServer = (...args) => { requireValue(native === net, 'UNSUPPORTED_DEPENDENCY'); return this.services.probe(...args); };
      const Server = function(...args) { return createServer(...args); };
      Object.defineProperty(Server, Symbol.hasInstance, { value: value => this.services.probes.has(value) || value?.owner === this.services });
      return { connect, createConnection: connect, isIP: net.isIP, isIPv4: net.isIPv4, isIPv6: net.isIPv6, ...(native === net ? { Server, createServer } : {}), ...(native === tls ? {
        rootCertificates: tls.rootCertificates,
        createSecureContext: tls.createSecureContext,
        checkServerIdentity: tls.checkServerIdentity,
        DEFAULT_CIPHERS: tls.DEFAULT_CIPHERS,
        DEFAULT_MIN_VERSION: tls.DEFAULT_MIN_VERSION,
        DEFAULT_MAX_VERSION: tls.DEFAULT_MAX_VERSION,
        getCiphers: tls.getCiphers,
      } : {}) };
    } },
  });
}
