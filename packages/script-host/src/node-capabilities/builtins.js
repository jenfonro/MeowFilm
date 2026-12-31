import * as crypto from 'node:crypto';
import * as net from 'node:net';
import * as tls from 'node:tls';
import * as zlib from 'node:zlib';
import * as url from 'node:url';
import * as os from 'node:os';
import stream from 'node:stream';
import streamPromises from 'node:stream/promises';
import * as web from 'node:stream/web';
import * as http2 from 'node:http2';
import * as buffer from 'node:buffer';
import * as util from 'node:util';
import * as events from 'node:events';
import * as asyncHooks from 'node:async_hooks';
import * as diagnostics from 'node:diagnostics_channel';
import * as querystring from 'node:querystring';
import * as assert from 'node:assert';
import * as worker from 'node:worker_threads';
import { StringDecoder } from 'node:string_decoder';
import { posix } from 'node:path';
import { performance } from 'node:perf_hooks';
import { requireValue } from '../errors.js';
import { loadCatWebValues } from '../native-loader.js';
import { dnsFacade } from '../network-boundary.js';


const { Request, Response } = loadCatWebValues();

function isRsaPkcs1RevertError(error) {
  const code = String(error?.code ?? '');
  const message = String(error?.message ?? '');
  return code === 'ERR_OSSL_RSA_PKCS1_PADDING' ||
    message.includes('CVE-2023-46809') ||
    message.includes('RSA_PKCS1_PADDING');
}

function toCipherBuffer(input) {
  if (Buffer.isBuffer(input)) return input;
  if (ArrayBuffer.isView(input)) return Buffer.from(input.buffer, input.byteOffset, input.byteLength);
  if (input instanceof ArrayBuffer) return Buffer.from(input);
  throw Object.assign(new TypeError('Invalid ciphertext buffer'), { code: 'ERR_INVALID_ARG_TYPE' });
}

function resolvePrivateKeyObject(privateKey) {
  if (privateKey instanceof crypto.KeyObject) return privateKey;
  if (privateKey && typeof privateKey === 'object' &&
    !Buffer.isBuffer(privateKey) && !ArrayBuffer.isView(privateKey) &&
    !(privateKey instanceof ArrayBuffer)) {
    if (privateKey.key instanceof crypto.KeyObject) return privateKey.key;
  }
  return crypto.createPrivateKey(privateKey);
}

function privateDecryptPkcs1Compat(privateKey, buffer) {
  const keyObj = resolvePrivateKeyObject(privateKey);
  const modulusLength = keyObj.asymmetricKeyDetails?.modulusLength;
  const modulusBytes = Number.isInteger(modulusLength) && modulusLength > 0
    ? Math.ceil(modulusLength / 8) : 0;
  if (modulusBytes < 11) {
    throw Object.assign(new Error('Invalid RSA private key modulus length'), {
      code: 'ERR_OSSL_RSA_KEY_SIZE_TOO_SMALL',
    });
  }
  const cipherBuf = toCipherBuffer(buffer);
  if (cipherBuf.length > modulusBytes) {
    throw Object.assign(new Error('Ciphertext length exceeds RSA modulus length'), {
      code: 'ERR_OSSL_RSA_DATA_GREATER_THAN_MOD_LEN',
    });
  }
  let padded = cipherBuf;
  if (cipherBuf.length < modulusBytes) {
    padded = Buffer.alloc(modulusBytes);
    cipherBuf.copy(padded, modulusBytes - cipherBuf.length);
  }
  const out = crypto.privateDecrypt({ key: keyObj, padding: crypto.constants.RSA_NO_PADDING }, padded);
  if (out.length !== modulusBytes || out[0] !== 0x00 || out[1] !== 0x02) {
    throw Object.assign(new Error('RSA PKCS#1 v1.5 decryption padding check failed'), {
      code: 'ERR_OSSL_RSA_PADDING_CHECK_FAILED',
    });
  }
  const sep = out.indexOf(0x00, 2);
  if (sep < 10) {
    throw Object.assign(new Error('RSA PKCS#1 v1.5 decryption padding check failed'), {
      code: 'ERR_OSSL_RSA_PADDING_CHECK_FAILED',
    });
  }
  return out.subarray(sep + 1);
}

function privateDecryptCompat(privateKey, buffer) {
  try {
    return crypto.privateDecrypt(privateKey, buffer);
  } catch (error) {
    const wantsPkcs1Padding = Boolean(
      privateKey &&
      typeof privateKey === 'object' &&
      !Buffer.isBuffer(privateKey) &&
      !ArrayBuffer.isView(privateKey) &&
      !(privateKey instanceof ArrayBuffer) &&
      !(privateKey instanceof crypto.KeyObject) &&
      privateKey.padding === crypto.constants.RSA_PKCS1_PADDING,
    );
    if (!wantsPkcs1Padding || !isRsaPkcs1RevertError(error)) throw error;
    return privateDecryptPkcs1Compat(privateKey, buffer);
  }
}

export function installBuiltins() {
    this.fs = this.volume.facade();
    for (const [name, method] of Object.entries(this.fs)) {
      if (typeof method !== 'function') continue;
      this.fs[name] = (...args) => {
        const scope = this.session.scope();
        if (typeof args.at(-1) === 'function') {
          const callback = args.pop();
          args.push((...values) => this.session.runCallback(callback, undefined, values, scope));
        }
        const value = method(...args);
        if (/^create(?:Read|Write)Stream$/.test(name)) this.observeEmitter(value);
        return value;
      };
    }
    this.fs.realpath.native = this.fs.realpath;
    this.fs.realpathSync.native = this.fs.realpathSync;
    this.timers = this.timerModule();
    this.process = this.processModule();
    // Keep the CommonJS constructor and its own statics separate from Node's singleton.
    const streams = function Stream(...args) {
      return new.target ? Reflect.construct(stream, args, new.target) :
        Reflect.apply(stream, this, args);
    };
    Object.setPrototypeOf(streams, Object.getPrototypeOf(stream));
    Object.defineProperties(streams, Object.getOwnPropertyDescriptors(stream));
    streams.Stream = streams;
    for (const name of ['pipeline', 'finished']) {
      const method = stream[name], owner = this;
      const managed = function(...args) {
        const index = name === 'pipeline' ? args.length - 1 : args.length === 2 ? 1 : 2;
        if (typeof args[index] === 'function')
          args[index] = owner.completionCallback(args[index]);
        return Reflect.apply(method, this, args);
      };
      Object.defineProperty(managed, util.promisify.custom,
        Object.getOwnPropertyDescriptor(method, util.promisify.custom));
      streams[name] = managed;
    }
    const wrapStream = Native => {
      const owner = this;
      function Managed(...args) {
        if (!new.target && this instanceof Native) {
          Reflect.apply(Native, this, args);
          return owner.ownStream(this);
        }
        return owner.ownStream(Reflect.construct(Native, args,
          new.target && new.target !== Managed ? new.target : Native));
      }
      Object.setPrototypeOf(Managed, Native);
      Managed.prototype = Native.prototype;
      // Writable's native check also recognizes Duplex without making every
      // Writable subclass an instanceof match for an unrelated Duplex.
      if (Object.hasOwn(Native, Symbol.hasInstance))
        Object.defineProperty(Managed, Symbol.hasInstance, {
          value(value) {
            return Reflect.apply(Native[Symbol.hasInstance],
              this === Managed ? Native : this, [value]);
          },
        });
      return Managed;
    };
    // Stream itself is an EventEmitter base, not a destroyable I/O resource.
    for (const name of ['Readable', 'Writable', 'Duplex', 'Transform', 'PassThrough'])
      streams[name] = wrapStream(stream[name]);
    for (const name of ['from', 'fromWeb', 'fromIterable', 'wrap']) {
      if (typeof stream.Readable[name] === 'function')
        streams.Readable[name] = (...args) => this.ownStream(stream.Readable[name](...args));
    }
    streams.Readable.toWeb = (...args) => this.ownWeb(stream.Readable.toWeb(...args), 'readableWeb');
    streams.Writable.fromWeb = (...args) => this.ownStream(stream.Writable.fromWeb(...args));
    streams.Writable.toWeb = (...args) => this.ownWeb(stream.Writable.toWeb(...args), 'writableWeb');
    streams.Duplex.from = (...args) => this.ownStream(stream.Duplex.from(...args));
    streams.Duplex.fromWeb = (...args) => this.ownStream(stream.Duplex.fromWeb(...args));
    streams.Duplex.toWeb = (...args) => {
      const pair = stream.Duplex.toWeb(...args);
      this.ownWeb(pair.readable, 'readableWeb');
      this.ownWeb(pair.writable, 'writableWeb');
      return pair;
    };
    const zlibs = { ...zlib };
    for (const name of ['Gzip', 'Gunzip', 'Deflate', 'Inflate', 'DeflateRaw', 'InflateRaw',
      'Unzip', 'BrotliCompress', 'BrotliDecompress', 'ZstdCompress', 'ZstdDecompress'])
      if (typeof zlib[name] === 'function') zlibs[name] = wrapStream(zlib[name]);
    for (const key of Object.keys(zlib)) if (/^create/.test(key) && typeof zlib[key] === 'function')
      zlibs[key] = (...args) => this.ownStream(zlib[key](...args));
    for (const name of ['gzip', 'gunzip', 'deflate', 'inflate', 'deflateRaw', 'inflateRaw',
      'unzip', 'brotliCompress', 'brotliDecompress', 'zstdCompress', 'zstdDecompress'])
      if (typeof zlib[name] === 'function')
        zlibs[name] = (...args) => this.nativeCall(zlib[name], zlib, args);
    const cryptos = { ...crypto, privateDecrypt: privateDecryptCompat };
    for (const name of ['randomBytes', 'randomFill', 'pbkdf2', 'scrypt', 'generateKey',
      'generateKeyPair', 'generatePrime', 'checkPrime', 'sign', 'verify'])
      cryptos[name] = (...args) => this.nativeCall(crypto[name], crypto, args);
    const subtleMethods = new Map();
    const subtle = new Proxy(crypto.subtle, { get: (target, name) => {
      const value = Reflect.get(target, name, target);
      if (typeof value !== 'function') return value;
      if (!subtleMethods.has(name)) subtleMethods.set(name, (...args) => {
        this.ownerScope().assertOpen();
        return this.session.trackAdapter(Reflect.apply(value, target, args));
      });
      return subtleMethods.get(name);
    } });
    cryptos.subtle = subtle;
    cryptos.webcrypto = new Proxy(crypto.webcrypto, { get: (target, name) => {
      if (name === 'subtle') return subtle;
      const value = Reflect.get(target, name, target);
      return typeof value === 'function' ? value.bind(target) : value;
    } });
    for (const [name, terminal, type] of [['createHash', 'digest', 'Hash'], ['createHmac', 'digest', 'Hmac'],
      ['createCipheriv', 'final', 'Cipheriv'], ['createDecipheriv', 'final', 'Decipheriv'],
      ['createSign', 'sign', 'Sign'], ['createVerify', 'verify', 'Verify']]) {
      cryptos[name] = (...args) => this.ownCryptoStream(crypto[name](...args), terminal);
      const Native = crypto[type], owner = this;
      function Managed(...args) {
        return owner.ownCryptoStream(Reflect.construct(Native, args,
          new.target && new.target !== Managed ? new.target : Native), terminal);
      }
      Object.setPrototypeOf(Managed, Native); Managed.prototype = Native.prototype;
      cryptos[type] = Managed;
    }
    const webs = { ...web };
    for (const [key, role] of Object.entries({ ReadableStream: 'readableWeb',
      WritableStream: 'writableWeb', TransformStream: 'transformWeb',
      CompressionStream: 'compressionWeb', DecompressionStream: 'decompressionWeb',
      TextEncoderStream: 'textEncoderStream', TextDecoderStream: 'textDecoderStream' })) {
      const Native = web[key], owner = this;
      function Managed(...args) {
        let value, ended = false;
        const finished = () => {
          ended = true;
          if (value) owner.forgetWeb(value);
        };
        if (['ReadableStream', 'WritableStream'].includes(key) && args[0]) {
          const underlying = args[0], input = Object.create(underlying);
          for (const method of ['pull', 'write'])
            if (typeof underlying[method] === 'function')
              input[method] = (...input) => underlying[method].apply(underlying, input);
          if (key === 'ReadableStream') input.start = controller => {
            for (const method of ['close', 'error']) {
              const original = controller[method];
              controller[method] = (...input) => {
                const result = original.apply(controller, input); finished(); return result;
              };
            }
            return underlying.start?.call(underlying, controller);
          };
          for (const method of key === 'WritableStream' ? ['close', 'abort'] : ['cancel']) {
            input[method] = (...input) => {
              const result = underlying[method]?.apply(underlying, input);
              Promise.resolve(result).then(finished, () => {});
              return result;
            };
          }
          args[0] = input;
        }
        value = owner.ownWeb(Reflect.construct(Native, args,
          new.target && new.target !== Managed ? new.target : Native), role);
        if (ended) finished();
        return value;
      }
      Object.setPrototypeOf(Managed, Native);
      Managed.prototype = Native.prototype;
      webs[key] = Managed;
    }
    const channels = new Map(), channelStores = new Map(), channelViews = new WeakMap();
    const managedChannel = channel => {
      if (channelViews.has(channel)) return channelViews.get(channel);
      const subscribe = callback => {
        this.ownerScope().assertOpen();
        if (typeof callback !== 'function') return channel.subscribe(callback);
        const scope = this.session.scope();
        const owner = this;
        function listener(...args) { return owner.session.runCallback(callback, this, args, scope); }
        channel.subscribe(listener);
        const subscriptions = channels.get(channel) ?? [];
        subscriptions.push({ callback, listener });
        channels.set(channel, subscriptions);
      };
      const unsubscribe = callback => {
        const subscriptions = channels.get(channel);
        const index = subscriptions?.findIndex(entry => entry.callback === callback) ?? -1;
        if (index < 0) return false;
        const removed = channel.unsubscribe(subscriptions[index].listener);
        subscriptions.splice(index, 1);
        if (!subscriptions.length) channels.delete(channel);
        return removed;
      };
      const bindStore = (store, transform) => {
        this.ownerScope().assertOpen();
        const scope = this.session.scope();
        const owner = this;
        const callback = typeof transform === 'function' ? function(...args) {
          return owner.session.runCallback(transform, this, args, scope);
        } : transform;
        const result = channel.bindStore(store, callback);
        const stores = channelStores.get(channel) ?? new Set();
        stores.add(store);
        channelStores.set(channel, stores);
        return result;
      };
      const unbindStore = store => {
        const removed = channel.unbindStore(store);
        const stores = channelStores.get(channel);
        stores?.delete(store);
        if (!stores?.size) channelStores.delete(channel);
        return removed;
      };
      const value = new Proxy(channel, { get(target, name, receiver) {
        if (name === 'subscribe') return subscribe;
        if (name === 'unsubscribe') return unsubscribe;
        if (name === 'bindStore') return bindStore;
        if (name === 'unbindStore') return unbindStore;
        // Node switches a Channel's prototype when its subscriber count changes.
        return Reflect.get(target, name, receiver);
      } });
      channelViews.set(channel, value);
      channelViews.set(value, value);
      return value;
    };
    const channel = name => managedChannel(diagnostics.channel(name));
    const managedTracing = tracing =>
      diagnostics.tracingChannel(Object.fromEntries(
        ['start', 'end', 'asyncStart', 'asyncEnd', 'error']
          .map(name => [name, managedChannel(tracing[name])])));
    const diagnosticModule = { ...diagnostics, channel,
      subscribe: (name, callback) => channel(name).subscribe(callback),
      unsubscribe: (name, callback) => channel(name).unsubscribe(callback),
      tracingChannel: (...args) => managedTracing(diagnostics.tracingChannel(...args)),
      Channel: function(...args) { return managedChannel(new diagnostics.Channel(...args)); },
    };
    Object.setPrototypeOf(diagnosticModule.Channel, diagnostics.Channel);
    diagnosticModule.Channel.prototype = diagnostics.Channel.prototype;
    this.subscriptions = channels;
    this.channelStores = channelStores;
    const owner = this;
    const wrap = (Native, observe) => {
      function Managed(...args) {
        return observe(Reflect.construct(Native, args,
          new.target && new.target !== Managed ? new.target : Native));
      }
      Object.setPrototypeOf(Managed, Native);
      Managed.prototype = Native.prototype;
      return Managed;
    };
    this.web = {
      Request: wrap(Request, value => owner.ownBody(value)),
      Response: wrap(Response, value => owner.ownBody(value)),
      Blob: wrap(buffer.Blob, value => owner.ownBlob(value)),
      File: wrap(buffer.File, value => owner.ownBlob(value)),
    };
    for (const name of ['json', 'redirect', 'error'])
      this.web.Response[name] = (...args) => this.ownBody(Response[name](...args));
    this.builtins = {
      fs: this.fs, 'fs/promises': this.fs.promises,
      buffer: { ...buffer, Blob: this.web.Blob, File: this.web.File },
      crypto: cryptos, zlib: zlibs, events: events.default,
      util, 'util/types': util.types, string_decoder: { StringDecoder },
      stream: streams, 'stream/promises': streamPromises, 'stream/web': webs,
      'readable-stream': streams, 'readable-stream/lib/stream.js': streams,
      path: posix, 'path-browserify': posix, 'path/posix': posix, 'path/win32': posix,
      process: this.process,
      async_hooks: asyncHooks, diagnostics_channel: diagnosticModule, querystring,
      assert: assert.default, 'assert/strict': assert.strict,
      timers: this.timers, 'timers/promises': this.promiseTimers(),
      url: { ...url, fileURLToPath: value => {
        const input = new URL(value);
        requireValue(input.protocol === 'file:' && !input.host, 'PERMISSION_DENIED');
        this.volume.path(decodeURIComponent(input.pathname), { missing: true });
        return decodeURIComponent(input.pathname);
      }, pathToFileURL: value => {
        this.volume.path(value, { missing: true });
        return new URL('file://' + posix.resolve('/', value));
      } },
      http: this.services.http, https: this.services.https,
      net: this.netFacade(net), tls: this.netFacade(tls),
      http2: { constants: http2.constants,
        connect: (input, options = {}, callback) => {
          requireValue(!this.services.stopping, 'SERVICE_CLOSED');
          if (typeof options === 'function') { callback = options; options = {}; }
          requireValue(!options.createConnection && options.socketPath === undefined &&
            options.fd === undefined && !options.path, 'PERMISSION_DENIED');
          const authority = new URL(input), target = this.services.outboundURL(authority);
          const local = this.services.mapLocal(authority.href) !== null;
          const client = http2.connect(target,
            this.services.tlsOptions(options, { client: true, local }));
          const request = client.request;
          client.request = (...args) => {
            this.services.assertDirectConnection(authority.hostname);
            return this.ownNetwork(request.apply(client, args), authority.hostname);
          };
          const owner = this;
          for (const name of ['ping', 'settings']) {
            const method = client[name];
            client[name] = function(...args) {
              const index = name === 'ping' && typeof args[0] === 'function' ? 0 : 1;
              owner.services.assertDirectConnection(authority.hostname);
              if (typeof args[index] === 'function')
                args[index] = owner.completionCallback(args[index]);
              return Reflect.apply(method, this, args);
            };
          }
          this.ownNetwork(client);
          if (typeof callback === 'function') client.once('connect', callback);
          return client;
        },
        getDefaultSettings: http2.getDefaultSettings, getPackedSettings: http2.getPackedSettings,
        getUnpackedSettings: http2.getUnpackedSettings },
      dns: dnsFacade(),
      os: { ...os, homedir: () => '/', tmpdir: () => '/tmp',
        userInfo: options => {
          const info = { uid: 0, gid: 0, username: 'sandbox', homedir: '/', shell: null };
          return options?.encoding === 'buffer'
            ? { ...info, username: buffer.Buffer.from(info.username), homedir: buffer.Buffer.from(info.homedir) }
            : info;
        } },
      perf_hooks: { performance }, tty: { isatty: () => false },
      worker_threads: { isMainThread: worker.isMainThread, threadId: worker.threadId,
        workerData: null, parentPort: null },
      constants: { ...this.fs.constants, ...crypto.constants, ...zlib.constants },
    };
    this.builtins['dns/promises'] = this.builtins.dns.promises;
    for (const name of Object.keys(this.builtins.dns.promises)) {
      const method = this.builtins.dns[name], promise = this.builtins.dns.promises[name];
      this.builtins.dns[name] = (...args) => this.nativeCall(method, undefined, args);
      this.builtins.dns.promises[name] = (...args) => {
        this.ownerScope().assertOpen();
        return this.session.trackAdapter(promise(...args));
      };
    }
}
