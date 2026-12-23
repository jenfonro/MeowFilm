import { state, taskContext, error, then, capability, parse, timer } from './globals.js';
import { ScriptBuffer, PortableURL, PortableURLSearchParams, byteView } from './encoding-crypto.js';
export const makeResponse = (value, headers = undefined) => {
    if (!headers) {
      headers = {};
      for (const [name, val] of Object.entries(value?.headers ?? {})) headers[name.toLowerCase()] = val;
    }
    const header = name => {
      if (!name) return headerValues;
      const key = String(name).trim().toLowerCase(), value = headers[key];
      if (key === 'set-cookie') return value === undefined ? [] : Array.isArray(value) ? value : [value];
      return Array.isArray(value) ? value.join(', ') : String(value ?? '');
    };
    const headerValues = {};
    for (const name of Object.keys(headers)) {
      const title = name.replace(/(^|-)([a-z])/g, (_match, prefix, letter) => prefix + letter.toUpperCase());
      headerValues[name] = headerValues[title] = String(header(name));
    }
    Object.defineProperties(headerValues, {
      get:{ value:name => header(name) },
      containsKey:{ value:name => Object.hasOwn(headers, String(name).trim().toLowerCase()) },
      toString:{ value:() => JSON.stringify(headerValues) },
    });
    const cookies = () => {
      const result = Object.fromEntries(header('set-cookie').flatMap(value => {
        const pair = String(value).split(';', 1)[0], index = pair.indexOf('=');
        return index > 0 ? [[pair.slice(0, index).trim(), pair.slice(index + 1).trim()]] : [];
      }));
      Object.defineProperties(result, {
        get:{ value:name => result[String(name ?? '').trim()] ?? '' },
        toString:{ value:() => Object.entries(result).map(([name, value]) => name+'='+value).join('; ') },
      });
      return result;
    };
    const headersFn = name => header(name);
    for (const [key, val] of Object.entries(value?.headers ?? {})) {
      Object.defineProperty(headersFn, key, { value:val, enumerable:true, configurable:true, writable:true });
    }
    const response = {
      statusCode:Number(value?.statusCode ?? value?.status ?? 0),
      statusMessage:String(value?.statusMessage ?? value?.statusText ?? ''),
      headers:headersFn, header,
      cookie:name => cookies().get(name), cookies, raw:() => raw,
      url:String(value?.url ?? ''),
      code() { return this.statusCode; },
      isSuccessful() { return this.statusCode >= 200 && this.statusCode < 300; },
      body() { return String(value?.data ?? value?.body ?? ''); },
      getBody() { return this.body(); },
      bodyBytes() { return ScriptBuffer.from(value?.body ?? []); },
      callTime() { return Number(value?.callTime ?? 0); },
      toString() { return this.body(); },
    };
    const raw = { headers:header, request:() => ({ url:() => response.url }), code:() => response.statusCode,
      priorResponse:() => null, isRedirect:() => value?.redirected === true };
    return response;
  };
export function makeBrowserResponse(value, fallbackUrl) {
    const details = value && typeof value === 'object' ? value : { data:String(value ?? '') };
    const headers = {};
    for (const [name, val] of Object.entries(details.headers ?? {})) headers[name.toLowerCase()] = val;
    const responseUrl = String(details.responseUrl ?? details.url ?? fallbackUrl ?? '');
    if (responseUrl !== fallbackUrl && !headers.location) headers.location = responseUrl;
    const response = state.makeResponse({ ...details,
      data:details.data ?? details.html ?? details.body ?? '',
      url:responseUrl, statusCode:details.statusCode ?? details.status ?? 200 }, headers);
    const { header, cookie, cookies, raw } = response;
    const url = () => response.url, code = () => response.statusCode;
    return {
      responseUrl, url, body:() => response.body(), header, headers:header,
      cookie, cookies, raw, code, statusCode:code,
      isSuccessful:() => response.isSuccessful(),
      toString:() => response.body(), [Symbol.toPrimitive]:() => response.body(),
    };
  }
export const requestObject = value => {
    if (value === undefined || value === null || value === '') return {};
    if (typeof value === 'string') {
      try { value = parse(value); } catch (_) { throw error('INVALID_ARGUMENT'); }
    }
    if (!value || typeof value !== 'object' || Array.isArray(value)) {
      throw error('INVALID_ARGUMENT');
    }
    return value;
  };
export class PortableAbortSignal {
    constructor() {
      this.aborted = false;
      this.reason = undefined;
      this.__listeners = new Set();
    }
    addEventListener(name, listener, options = {}) {
      if (name !== 'abort' || typeof listener !== 'function') return;
      if (this.aborted) {
        listener.call(this, { type:'abort', target:this });
        return;
      }
      this.__listeners.add({ listener, once:Boolean(options && options.once) });
    }
    removeEventListener(name, listener) {
      if (name !== 'abort') return;
      for (const entry of this.__listeners) {
        if (entry.listener === listener) this.__listeners.delete(entry);
      }
    }
    throwIfAborted() {
      if (this.aborted) throw this.reason || error('CANCELLED');
    }
    __abort(reason) {
      if (this.aborted) return;
      this.aborted = true;
      this.reason = reason || error('CANCELLED');
      const entries = [...this.__listeners];
      for (const entry of entries) {
        if (entry.once) this.__listeners.delete(entry);
        try { entry.listener.call(this, { type:'abort', target:this }); } catch (_) {}
      }
      if (typeof this.onabort === 'function') {
        try { this.onabort.call(this, { type:'abort', target:this }); } catch (_) {}
      }
    }
  }
export class PortableAbortController {
    constructor() { this.signal = new PortableAbortSignal(); }
    abort(reason) { this.signal.__abort(reason || error('CANCELLED')); }
  }
PortableAbortSignal.abort = reason => {
    const controller = new PortableAbortController();
    controller.abort(reason);
    return controller.signal;
  };
PortableAbortSignal.timeout = milliseconds => {
    const controller = new PortableAbortController();
    timer(() => controller.abort(error('TIMEOUT')), Math.max(0, Number(milliseconds) || 0), false, []);
    return controller.signal;
  };
globalThis.AbortController = PortableAbortController;
globalThis.AbortSignal = PortableAbortSignal;
export class PortableHeaders {
    constructor(input = {}) {
      this.__values = new Map();
      const entries = input instanceof PortableHeaders ? input.entries()
        : Array.isArray(input) || input && typeof input[Symbol.iterator] === 'function'
          ? input : Object.entries(input || {});
      for (const entry of entries) {
        if (!entry || typeof entry[Symbol.iterator] !== 'function') throw error('INVALID_ARGUMENT');
        const pair = Array.from(entry);
        if (pair.length !== 2) throw error('INVALID_ARGUMENT');
        const [name, raw] = pair;
        const values = Array.isArray(raw) ? raw : [raw];
        for (const value of values) this.append(name, value);
      }
    }
    get(name) { return this.__values.get(String(name).toLowerCase()) ?? null; }
    has(name) { return this.__values.has(String(name).toLowerCase()); }
    set(name, value) { this.__values.set(String(name).toLowerCase(), String(value)); }
    append(name, value) {
      const key = String(name).toLowerCase();
      const previous = this.__values.get(key);
      this.__values.set(key, previous ? previous + ', ' + String(value) : String(value));
    }
    delete(name) { this.__values.delete(String(name).toLowerCase()); }
    entries() { return this.__values.entries(); }
    keys() { return this.__values.keys(); }
    values() { return this.__values.values(); }
    forEach(callback, thisArg) {
      for (const [name, value] of this.__values) callback.call(thisArg, value, name, this);
    }
    [Symbol.iterator]() { return this.entries(); }
    toJSON() { return Object.fromEntries(this.__values); }
  }
export class PortableResponse {
    constructor(value) {
      this.__value = value || {};
      this.status = Number(this.__value.statusCode ?? this.__value.status ?? 0);
      this.statusText = String(this.__value.statusMessage ?? this.__value.statusText ?? '');
      this.url = String(this.__value.url ?? '');
      this.headers = new PortableHeaders(this.__value.headers);
      this.ok = this.status >= 200 && this.status < 300;
      this.redirected = false;
      this.type = 'basic';
      this.bodyUsed = false;
    }
    async text() {
      this.bodyUsed = true;
      return String(this.__value.data ?? this.__value.content ?? this.__value.body ?? '');
    }
    async json() { return parse(await this.text()); }
    async arrayBuffer() {
      this.bodyUsed = true;
      const bytes = this.__value.body instanceof Uint8Array
        ? ScriptBuffer.from(this.__value.body)
        : ScriptBuffer.from(String(this.__value.data ?? this.__value.content ?? this.__value.body ?? ''));
      return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    }
    clone() { return new PortableResponse(this.__value); }
  }
export const waitWithSignal = (promise, signal) => {
    if (!signal) return promise;
    if (signal.aborted) return Promise.reject(signal.reason || error('CANCELLED'));
    return new Promise((resolve, reject) => {
      const abort = () => reject(signal.reason || error('CANCELLED'));
      signal.addEventListener('abort', abort, { once:true });
      then(then(promise, resolve, reject),
        () => signal.removeEventListener('abort', abort),
        () => signal.removeEventListener('abort', abort));
    });
  };
globalThis.Headers = PortableHeaders;
globalThis.Response = PortableResponse;
globalThis.fetch = async (input, options = {}) => {
    options = options || {};
    const taskId = taskContext();
    const inputUrl = String(input?.url ?? input);
    const url = state.protocol === 'qysg'
      ? new PortableURL(inputUrl, globalThis.location.href).href : inputUrl;
    const method = String(options.method ?? input?.method ?? 'GET').toUpperCase();
    const headers = new PortableHeaders(options.headers ?? input?.headers ?? {});
    const rawBody = options.body ?? input?.body ?? '';
    let body;
    if (rawBody instanceof PortableURLSearchParams) {
      body = rawBody.toString();
      if (!headers.has('content-type')) {
        headers.set('content-type', 'application/x-www-form-urlencoded;charset=UTF-8');
      }
    } else if (rawBody instanceof ArrayBuffer || ArrayBuffer.isView(rawBody)) {
      body = byteView(rawBody);
    } else {
      body = typeof rawBody === 'string' ? rawBody : String(rawBody ?? '');
    }
    const contentType = headers.get('content-type') || '';
    let request;
    if (state.protocol === 'qysg') {
      request = capability(taskId, 'bridge.call', {
        name:'http',
        args:[method, url, body, headers.toJSON(), options.redirect !== 'manual', contentType],
      });
    } else if (state.protocol === 'cat') {
      request = capability(taskId, 'cat.request', {
        url,
        options:{ method, headers:headers.toJSON(), body,
          followRedirect:options.redirect !== 'manual' },
      });
    } else {
      request = capability(taskId, 'legado.request', {
        url, method, headers:headers.toJSON(), body,
        followRedirect:options.redirect !== 'manual',
      });
    }
    return new PortableResponse(await waitWithSignal(request, options.signal ?? input?.signal));
  };
export const guarded = (target, path) => new Proxy(target, {
    get(value, property) {
      if (property === Symbol.toStringTag) return path;
      if (property === 'then' && !Object.prototype.hasOwnProperty.call(value, property)) return undefined;
      if (property in value) return value[property];
      throw error('UNSUPPORTED_DEPENDENCY');
    },
    set() { throw error('UNSUPPORTED_DEPENDENCY'); },
  });
state.makeResponse = makeResponse;
state.makeBrowserResponse = makeBrowserResponse;
state.requestObject = requestObject;
state.guarded = guarded;
