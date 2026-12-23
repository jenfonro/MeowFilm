import { state, taskContext, error, call, size, isView, isArray, sync, capability } from './globals.js';
export class ScriptBuffer extends Uint8Array {
    static from(input, encoding = 'utf8', length) {
      if (typeof input === 'string') return new ScriptBuffer(call('util', 'encode', [input, encoding]));
      if (input instanceof ArrayBuffer) {
        const offset = typeof encoding === 'number' ? encoding : 0;
        const count = length === undefined ? input.byteLength - offset : length;
        return new ScriptBuffer(input, offset, size(count));
      }
      if (isView(input) || isArray(input)) return new ScriptBuffer(input);
      throw error('INVALID_ARGUMENT');
    }
    static alloc(count, fill = 0, encoding) {
      const value = new ScriptBuffer(size(count));
      if (typeof fill === 'number') value.fill(fill);
      else {
        const pattern = ScriptBuffer.from(fill, encoding);
        for (let index = 0; pattern.length && index < value.length; index++) value[index] = pattern[index % pattern.length];
      }
      return value;
    }
    static allocUnsafe(count) { return ScriptBuffer.alloc(count); }
    static isBuffer(value) { return value instanceof ScriptBuffer; }
    static byteLength(value, encoding) {
      return typeof value === 'string' ? ScriptBuffer.from(value, encoding).length : value.byteLength;
    }
    static concat(values, length = values.reduce((total, value) => total + value.length, 0)) {
      const result = ScriptBuffer.alloc(length);
      let offset = 0;
      for (const value of values) {
        const count = Math.min(value.length, length - offset);
        if (count <= 0) break;
        result.set(value.subarray(0, count), offset);
        offset += count;
      }
      return result;
    }
    static compare(left, right) {
      left = ScriptBuffer.from(left); right = ScriptBuffer.from(right);
      const count = Math.min(left.length, right.length);
      for (let index = 0; index < count; index++) {
        if (left[index] !== right[index]) return left[index] < right[index] ? -1 : 1;
      }
      return left.length === right.length ? 0 : left.length < right.length ? -1 : 1;
    }
    toString(encoding = 'utf8', start = 0, end = this.length) {
      return call('util', 'decode', [this, encoding, start, end]);
    }
    slice(start, end) { return this.subarray(start, end); }
    equals(other) { return this.length === other.length && this.every((byte, index) => byte === other[index]); }
    compare(other) { return ScriptBuffer.compare(this, other); }
    copy(target, targetStart = 0, sourceStart = 0, sourceEnd = this.length) {
      const source = this.subarray(sourceStart, sourceEnd);
      const count = Math.min(source.length, target.length - targetStart);
      if (count > 0) target.set(source.subarray(0, count), targetStart);
      return Math.max(0, count);
    }
    write(value, offset = 0, length, encoding = 'utf8') {
      if (typeof length === 'string') { encoding = length; length = undefined; }
      const bytes = ScriptBuffer.from(String(value), encoding);
      const count = Math.min(length ?? bytes.length, bytes.length, this.length - offset);
      if (count > 0) this.set(bytes.subarray(0, count), offset);
      return Math.max(0, count);
    }
    readUInt8(offset = 0) { return this[offset]; }
    readUInt16BE(offset = 0) { return new DataView(this.buffer, this.byteOffset, this.byteLength).getUint16(offset); }
    readUInt16LE(offset = 0) { return new DataView(this.buffer, this.byteOffset, this.byteLength).getUint16(offset, true); }
    readUInt32BE(offset = 0) { return new DataView(this.buffer, this.byteOffset, this.byteLength).getUint32(offset); }
    readUInt32LE(offset = 0) { return new DataView(this.buffer, this.byteOffset, this.byteLength).getUint32(offset, true); }
    writeUInt8(value, offset = 0) { this[offset] = value; return offset + 1; }
    writeUInt16BE(value, offset = 0) {
      new DataView(this.buffer, this.byteOffset, this.byteLength).setUint16(offset, value); return offset + 2;
    }
    writeUInt16LE(value, offset = 0) {
      new DataView(this.buffer, this.byteOffset, this.byteLength).setUint16(offset, value, true); return offset + 2;
    }
    writeUInt32BE(value, offset = 0) {
      new DataView(this.buffer, this.byteOffset, this.byteLength).setUint32(offset, value); return offset + 4;
    }
    writeUInt32LE(value, offset = 0) {
      new DataView(this.buffer, this.byteOffset, this.byteLength).setUint32(offset, value, true); return offset + 4;
    }
    toJSON() { return { type:'Buffer', data:Array.from(this) }; }
  }
export const byteView = value => value instanceof ArrayBuffer
    ? new ScriptBuffer(value)
    : ArrayBuffer.isView(value)
      ? new ScriptBuffer(value.buffer, value.byteOffset, value.byteLength)
      : ScriptBuffer.from(value);
export const latin1WebLabels = new Set([
    'ansi_x3.4-1968', 'ascii', 'cp1252', 'cp819', 'csisolatin1', 'ibm819',
    'iso-8859-1', 'iso-ir-100', 'iso8859-1', 'iso88591', 'iso_8859-1',
    'iso_8859-1:1987', 'l1', 'latin1', 'us-ascii', 'windows-1252', 'x-cp1252',
  ]);
globalThis.Buffer = ScriptBuffer;
globalThis.TextEncoder = class { encode(value = '') { return ScriptBuffer.from(String(value)); } };
globalThis.TextDecoder = class {
    constructor(encoding = 'utf8', { ignoreBOM = false } = {}) {
      const label = String(encoding).trim().toLowerCase();
      this.encoding = latin1WebLabels.has(label) ? 'windows-1252' : label;
      this.ignoreBOM = Boolean(ignoreBOM);
    }
    decode(value = new Uint8Array()) {
      const bytes = value instanceof ArrayBuffer ? new Uint8Array(value)
        : isView(value) ? new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
          : ScriptBuffer.from(value);
      const text = call('util', 'decode', [bytes, this.encoding]).toWellFormed();
      return !this.ignoreBOM && text.charCodeAt(0) === 0xfeff ? text.slice(1) : text;
    }
  };
globalThis.btoa = value => ScriptBuffer.from(String(value), 'latin1').toString('base64');
globalThis.atob = value => ScriptBuffer.from(String(value), 'base64').toString('latin1');
export const decodeQuery = value => {
    try { return decodeURIComponent(String(value).replace(/\+/g, ' ')); }
    catch (_) { return String(value); }
  };
export class PortableURLSearchParams {
    constructor(input = '', changed) {
      this.__changed = changed;
      this.__pairs = [];
      this.__replace(input);
    }
    __replace(input) {
      this.__pairs = [];
      if (input instanceof PortableURLSearchParams) this.__pairs = input.__pairs.map(pair => pair.slice());
      else if (typeof input === 'string') {
        const source = input.startsWith('?') ? input.slice(1) : input;
        if (source) for (const part of source.split('&')) {
          const separator = part.indexOf('=');
          this.__pairs.push([
            decodeQuery(separator < 0 ? part : part.slice(0, separator)),
            decodeQuery(separator < 0 ? '' : part.slice(separator + 1)),
          ]);
        }
      } else if (Array.isArray(input) || input?.[Symbol.iterator]) {
        for (const pair of input) {
          if (!pair || pair.length !== 2) throw error('INVALID_ARGUMENT');
          this.__pairs.push([String(pair[0]), String(pair[1])]);
        }
      } else if (input && typeof input === 'object') {
        for (const [key, value] of Object.entries(input)) this.__pairs.push([key, String(value)]);
      }
    }
    __commit() { this.__changed?.(this.toString()); }
    append(name, value) { this.__pairs.push([String(name), String(value)]); this.__commit(); }
    delete(name, value) {
      name = String(name);
      this.__pairs = this.__pairs.filter(pair =>
        pair[0] !== name || arguments.length > 1 && pair[1] !== String(value));
      this.__commit();
    }
    get(name) { return this.__pairs.find(pair => pair[0] === String(name))?.[1] ?? null; }
    getAll(name) { return this.__pairs.filter(pair => pair[0] === String(name)).map(pair => pair[1]); }
    has(name, value) {
      name = String(name);
      return this.__pairs.some(pair => pair[0] === name &&
        (arguments.length < 2 || pair[1] === String(value)));
    }
    set(name, value) {
      name = String(name); value = String(value);
      const next = [];
      let inserted = false;
      for (const pair of this.__pairs) {
        if (pair[0] !== name) next.push(pair);
        else if (!inserted) { next.push([name, value]); inserted = true; }
      }
      if (!inserted) next.push([name, value]);
      this.__pairs = next;
      this.__commit();
    }
    sort() {
      this.__pairs = this.__pairs.map((pair, index) => ({ pair, index }))
        .sort((a, b) => a.pair[0] < b.pair[0] ? -1 : a.pair[0] > b.pair[0] ? 1 : a.index - b.index)
        .map(value => value.pair);
      this.__commit();
    }
    forEach(callback, thisArg) {
      for (const [name, value] of this.__pairs) callback.call(thisArg, value, name, this);
    }
    entries() { return this.__pairs.map(pair => pair.slice())[Symbol.iterator](); }
    keys() { return this.__pairs.map(pair => pair[0])[Symbol.iterator](); }
    values() { return this.__pairs.map(pair => pair[1])[Symbol.iterator](); }
    get size() { return this.__pairs.length; }
    toString() {
      return this.__pairs.map(([name, value]) =>
        encodeURIComponent(name).replace(/%20/g, '+') + '=' +
        encodeURIComponent(value).replace(/%20/g, '+')).join('&');
    }
    [Symbol.iterator]() { return this.entries(); }
  }
export class PortableURL {
    constructor(value, base) {
      this.__apply(sync(taskContext(), 'common.url', {
        value:String(value), ...(base === undefined ? {} : { base:String(base) }),
      }));
      this.searchParams = new PortableURLSearchParams(this.search, query => {
        this.__set('search', query ? '?' + query : '');
      });
    }
    __apply(parts) {
      for (const key of ['href','protocol','username','password','hostname','port','host',
        'origin','pathname','search','hash']) this['__' + key] = String(parts[key] ?? '');
      if (this.searchParams) this.searchParams.__replace(this.__search);
    }
    __set(name, value) {
      this.__apply(sync(taskContext(), 'common.url', {
        value:this.__href, set:{ name, value:String(value) },
      }));
    }
    get href() { return this.__href; } set href(value) {
      this.__apply(sync(taskContext(), 'common.url', { value:String(value) }));
    }
    get protocol() { return this.__protocol; } set protocol(value) { this.__set('protocol', value); }
    get username() { return this.__username; } set username(value) { this.__set('username', value); }
    get password() { return this.__password; } set password(value) { this.__set('password', value); }
    get hostname() { return this.__hostname; } set hostname(value) { this.__set('hostname', value); }
    get port() { return this.__port; } set port(value) { this.__set('port', value); }
    get host() { return this.__host; } set host(value) { this.__set('host', value); }
    get origin() { return this.__origin; }
    get pathname() { return this.__pathname; } set pathname(value) { this.__set('pathname', value); }
    get search() { return this.__search; } set search(value) { this.__set('search', value); }
    get hash() { return this.__hash; } set hash(value) { this.__set('hash', value); }
    toString() { return this.href; }
    toJSON() { return this.href; }
  }
globalThis.URL = PortableURL;
globalThis.URLSearchParams = PortableURLSearchParams;
export function createJava(taskId, bindings, dom) {
    let currentContent = bindings.result;
    let currentBaseUrl = String(bindings.baseUrl ?? '');
    const ruleContent = value => {
      if (value instanceof state.NodeHandle) {
        return {
          __meowMarkup:value.outerHTML,
          __meowNodeType:value.nodeType,
        };
      }
      if (value instanceof state.JsoupSelection) return { __meowMarkup:value.outerHtml() };
      return value;
    };
    const request = async (method, url, body, headers) => {
      const parts = sync(taskId, 'legado.requestParts', { value:url });
      const options = parts.options;
      const response = await capability(taskId, 'legado.request', {
        method:String(options.method ?? method ?? 'GET').toUpperCase(),
        url:parts.url,
        body:options.body ?? (body == null ? '' : body),
        headers:{ ...state.requestObject(options.headers), ...state.requestObject(headers) },
        contentType:options.contentType,
        charset:options.charset,
        timeout:options.timeout,
        followRedirect:options.followRedirect ?? options.followRedirects,
        follow_max:options.follow_max,
      });
      const type = String(options.type ?? '').toLowerCase();
      if (type === 'hex' || type === 'base64') {
        const data = ScriptBuffer.from(response?.body ?? []).toString(type);
        return state.makeResponse({ ...response, data });
      }
      return state.makeResponse(response);
    };
    const runtimeInfo = () => sync(taskId, 'legado.runtimeInfo', {});
    const browser = async (url, title) => {
      const target = String(url ?? '').trim() || String(bindings.source?.bookSourceUrl ?? '');
      const value = await capability(taskId, 'legado.web', {
        mode:'browser', url:target, title:String(title || ''),
      });
      return state.makeBrowserResponse(value, target);
    };
    const webView = (html, url, script, sourceRegex, overrideUrlRegex, delayTime) =>
      capability(taskId, 'legado.web', {
        mode:'webview', html:String(html || ''), url:String(url ?? '').trim() || currentBaseUrl,
        script:String(script || ''), sourceRegex:String(sourceRegex || ''),
        overrideUrlRegex:String(overrideUrlRegex || ''), delayTime:Number(delayTime),
      });
    const variable = key => {
      const value = sync(taskId, 'legado.variableGet', { key:String(key) });
      return value === null || value === undefined
        ? sync(taskId, 'legado.sourceGet', { key:String(key) }) : value;
    };
    const ruleString = (value, isUrl) => {
      const raw = String(value ?? '');
      if (!isUrl || !raw) return raw;
      const comma = raw.indexOf(',{');
      const urlPart = comma > 0 ? raw.slice(0, comma) : raw;
      const suffix = comma > 0 ? raw.slice(comma) : '';
      try { return new PortableURL(urlPart, currentBaseUrl || undefined).href + suffix; }
      catch (_) { return raw; }
    };
    const java = {
      ajax: async (url, headers) => (await request('GET', url, '', headers)).body(),
      aJax: async (url, headers) => (await request('GET', url, '', headers)).body(),
      ajaxAll: async urls => Promise.all(Array.from(urls || []).map(url => request('GET', url, '', {}))),
      get: async (value, headers) => {
        const text = String(value ?? '');
        if (headers !== undefined || value && typeof value === 'object' ||
            /^(?:https?|https?2):\/\//i.test(text) || text.startsWith('/')) {
          return request('GET', value, '', headers);
        }
        if (text === 'bookName') return String(bindings.book?.name ?? '');
        if (text === 'title') return String(bindings.chapter?.title ?? bindings.chapter?.name ?? '');
        return variable(text);
      },
      head: async (url, headers) => request('HEAD', url, '', headers),
      post: async (url, body, headers) => request('POST', url, body, headers),
      postForm: async (url, body, headers = {}) =>
        request('POST', url, body, { 'Content-Type':'application/x-www-form-urlencoded', ...headers }),
      postJson: async (url, body, headers = {}) =>
        request('POST', url, typeof body === 'string' ? body : JSON.stringify(body),
          { 'Content-Type':'application/json', ...headers }),
      fetch: async (url, options = {}) => request(
        String(options.method ?? 'GET').toUpperCase(), url, options.body ?? options.data ?? '',
        options.headers ?? {},
      ),
      connect: async (url, headers) => request('GET', url, '', headers),
      connectUrl: async (url, headers) => (await request('GET', url, '', headers)).url,
      getString: (rule, content = currentContent, isUrl = false) => {
        if (typeof content === 'boolean') { isUrl = content; content = currentContent; }
        const value = sync(taskId, 'legado.ruleString', { rule:String(rule), content:ruleContent(content) });
        return ruleString(value, isUrl);
      },
      getElement: (rule, content = currentContent) => java.getElements(rule, content).first() ?? '',
      getElements: (rule, content = currentContent) => new state.JsoupSelection(taskId,
        sync(taskId, 'legado.ruleValues', {
          rule:String(rule), content:ruleContent(content),
        }).map(value => state.hydrateValue(taskId, value)), currentBaseUrl),
      getStringList: (rule, content = currentContent, isUrl = false) => {
        if (typeof content === 'boolean') { isUrl = content; content = currentContent; }
        return java.getElements(rule, content).toArray().map(item => ruleString(item, isUrl));
      },
      setContent: (content, url = currentBaseUrl) => {
        currentContent = content;
        currentBaseUrl = String(url ?? '');
        return content;
      },
      put: (key, value) => {
        sync(taskId, 'legado.variableSet', { key:String(key), value });
        return value;
      },
      getVariable: variable,
      getCookie: async (url, name = '') => {
        const header = await capability(taskId, 'legado.cookieGet', { url:String(url) });
        if (!name) return header;
        const item = String(header).split(';').map(value => value.trim())
          .find(value => value.startsWith(String(name) + '='));
        return item ? item.slice(String(name).length + 1) : '';
      },
      clearCookie: async url => capability(taskId, 'legado.cookieClear', { url:String(url) }),
      setCookie: async (url, value) =>
        capability(taskId, 'legado.cookieSet', { url:String(url), value:String(value) }),
      removeCookie: async url => capability(taskId, 'legado.cookieClear', { url:String(url) }),
      log: () => undefined,
      toast: () => undefined,
      longToast: () => undefined,
      md5Encode: value => call('util', 'md5', [ScriptBuffer.from(String(value))]),
      md5Encode16: value => call('util', 'md5', [ScriptBuffer.from(String(value))]).slice(8, 24),
      base64Encode: value => ScriptBuffer.from(String(value)).toString('base64'),
      base64Decode: value => ScriptBuffer.from(String(value), 'base64').toString(),
      base64DecodeToString: value => ScriptBuffer.from(String(value), 'base64').toString(),
      base64DecodeToByteArray: value => ScriptBuffer.from(String(value), 'base64'),
      hexEncodeToString: value => ScriptBuffer.from(value).toString('hex'),
      hexDecodeToByteArray: value => ScriptBuffer.from(String(value), 'hex'),
      hexDecodeToString: (value, encoding = 'utf8') =>
        ScriptBuffer.from(String(value), 'hex').toString(encoding),
      strToBytes: (value, encoding = 'utf8') => ScriptBuffer.from(String(value), encoding),
      bytesToStr: (value, encoding = 'utf8') => ScriptBuffer.from(value).toString(encoding),
      digestHex: (value, algorithm = 'MD5') =>
        call('util', 'digest', [String(algorithm).toLowerCase().replace('-', ''), byteView(value)]),
      encodeURI: value => encodeURI(String(value)),
      urlEncode: value => encodeURIComponent(String(value)),
      urlDecode: value => { try { return decodeURIComponent(String(value)); } catch (_) { return String(value); } },
      randomUUID: () => {
        const bytes = ScriptBuffer.from(call('util', 'random', [16]));
        bytes[6] = (bytes[6] & 15) | 64; bytes[8] = (bytes[8] & 63) | 128;
        const hex = Array.from(bytes, value => value.toString(16).padStart(2,'0')).join('');
        return hex.slice(0,8)+'-'+hex.slice(8,12)+'-'+hex.slice(12,16)+'-'+hex.slice(16,20)+'-'+hex.slice(20);
      },
      startBrowser: browser,
      startBrowserAwait: browser,
      showBrowser: browser,
      openUrl: async url => capability(taskId, 'legado.web', { mode:'openUrl', url:String(url) }),
      getVerificationCode: async (url, headers) =>
        capability(taskId, 'legado.web', { mode:'verificationCode', url:String(url || ''), headers:headers || {} }),
      webView: (html, url, script = '', delayTime = 1000) => webView(html, url, script, '', '', delayTime),
      webViewGetSource: (html, url, script = '', sourceRegex = '', delayTime = 1000) =>
        webView(html, url, script, sourceRegex, '', delayTime),
      webViewGetOverrideUrl: (html, url, script = '', overrideUrlRegex = '', delayTime = 1000) =>
        webView(html, url, script, '', overrideUrlRegex, delayTime),
      getWebViewUA: () => runtimeInfo().userAgent,
      androidId: () => runtimeInfo().deviceId,
      deviceID: () => runtimeInfo().deviceId,
      getAppVariant: () => runtimeInfo().appVariant,
      htmlFormat: value => sync(taskId, 'legado.htmlToText', { value:String(value ?? '') }),
      timeFormat: (value, pattern = 'yyyy-MM-dd HH:mm') => {
        const date = new Date(Number(value));
        if (!Number.isFinite(date.getTime())) return '';
        const pad = number => String(number).padStart(2, '0');
        return String(pattern)
          .replace(/yyyy/g, String(date.getFullYear()))
          .replace(/MM/g, pad(date.getMonth() + 1))
          .replace(/dd/g, pad(date.getDate()))
          .replace(/HH/g, pad(date.getHours()))
          .replace(/mm/g, pad(date.getMinutes()))
          .replace(/ss/g, pad(date.getSeconds()));
      },
      timeFormatUTC: (value, pattern = 'yyyy-MM-dd HH:mm') => {
        const date = new Date(Number(value));
        if (!Number.isFinite(date.getTime())) return '';
        const pad = number => String(number).padStart(2, '0');
        return String(pattern)
          .replace(/yyyy/g, String(date.getUTCFullYear()))
          .replace(/MM/g, pad(date.getUTCMonth() + 1))
          .replace(/dd/g, pad(date.getUTCDate()))
          .replace(/HH/g, pad(date.getUTCHours()))
          .replace(/mm/g, pad(date.getUTCMinutes()))
          .replace(/ss/g, pad(date.getUTCSeconds()));
      },
      getBookSourceUrl: () => String(bindings.source?.bookSourceUrl ?? ''),
      getFromMemory: key => sync(taskId, 'legado.variableGet', { key:String(key) }),
      putMemory: (key, value) => {
        sync(taskId, 'legado.variableSet', { key:String(key), value });
        return value;
      },
    };
    const cookie = {
      getCookie: async url => capability(taskId, 'legado.cookieGet', { url:String(url) }),
      getKey: async (url, name) => {
        const header = await cookie.getCookie(url);
        const item = String(header).split(';').map(value => value.trim()).find(value => value.startsWith(String(name)+'='));
        return item ? item.slice(String(name).length + 1) : '';
      },
      setCookie: async (url, value) => capability(taskId, 'legado.cookieSet', { url:String(url), value:String(value) }),
      removeCookie: async url => capability(taskId, 'legado.cookieClear', { url:String(url) }),
    };
    const cache = {
      get: async key => capability(taskId, 'legado.storageGet', { key:String(key) }),
      put: async (key, value) => capability(taskId, 'legado.storageSet', { key:String(key), value }),
      delete: async key => capability(taskId, 'legado.storageDelete', { key:String(key) }),
      remove: async key => capability(taskId, 'legado.storageDelete', { key:String(key) }),
      getFromMemory: key => sync(taskId, 'legado.variableGet', { key:String(key) }),
      putMemory: (key, value) => {
        sync(taskId, 'legado.variableSet', { key:String(key), value });
        return value;
      },
      deleteMemory: key => {
        sync(taskId, 'legado.variableSet', { key:String(key), value:null });
        return true;
      },
    };
    const source = Object.assign({}, bindings.source || {});
    source.getVariable = () => sync(taskId, 'legado.sourceVariableGet', {});
    source.setVariable = value =>
      sync(taskId, 'legado.sourceVariableSet', { value:String(value ?? '') });
    source.putVariable = source.setVariable;
    source.get = key => sync(taskId, 'legado.sourceGet', { key:String(key) });
    source.put = (key, value) => sync(taskId, 'legado.sourceSet', { key:String(key), value });
    source.getBookSourceUrl = () => String(source.bookSourceUrl ?? '');
    source.getLoginInfo = async () => capability(taskId, 'legado.storageGet', { key:'loginInfo' });
    source.getLoginInfoMap = async () => {
      const value = await source.getLoginInfo();
      if (value && typeof value === 'object') return value;
      try { return JSON.parse(String(value || '{}')); } catch (_) { return {}; }
    };
    source.putLoginInfo = async value =>
      capability(taskId, 'legado.storageSet', { key:'loginInfo', value });
    source.removeLoginInfo = async () =>
      capability(taskId, 'legado.storageDelete', { key:'loginInfo' });
    source.getLoginHeader = async () =>
      capability(taskId, 'legado.storageGet', { key:'loginHeader' });
    source.getLoginHeaderMap = async () => {
      const value = await source.getLoginHeader();
      if (value && typeof value === 'object') return value;
      try { return JSON.parse(String(value || '{}')); } catch (_) { return {}; }
    };
    source.putLoginHeader = async value =>
      capability(taskId, 'legado.storageSet', { key:'loginHeader', value });
    source.removeLoginHeader = async () =>
      capability(taskId, 'legado.storageDelete', { key:'loginHeader' });
    const book = Object.assign({}, bindings.book || {});
    book.getVariable = key => sync(taskId, 'legado.bookVariableGet', { key:String(key || 'custom') });
    book.setVariable = (key, value) => {
      if (value === undefined) { value = key; key = 'custom'; }
      return sync(taskId, 'legado.bookVariableSet', { key:String(key), value });
    };
    book.putVariable = book.setVariable;
    const Jsoup = {
      parse(value, baseUrl = currentBaseUrl) {
        const parsed = sync(taskId, 'dom.parse', { html:String(value ?? '') });
        return new state.JsoupSelection(taskId,
          [new state.NodeHandle(taskId, parsed.rootId)], String(baseUrl ?? ''));
      },
      connect(url) {
        const state = { url:String(url), headers:{}, body:'', method:'GET' };
        const builder = {
          header(key, value) { state.headers[String(key)] = String(value); return builder; },
          headers(value) { Object.assign(state.headers, value || {}); return builder; },
          data(value) { state.body = typeof value === 'string' ? value : JSON.stringify(value); return builder; },
          ignoreContentType() { return builder; },
          userAgent(value) { state.headers['User-Agent'] = String(value); return builder; },
          timeout() { return builder; },
          get: async () => {
            const response = await request('GET', state.url, '', state.headers);
            return Jsoup.parse(response.body(), response.url || state.url);
          },
          post: async () => {
            const response = await request('POST', state.url, state.body, state.headers);
            return Jsoup.parse(response.body(), response.url || state.url);
          },
          execute: async () => request(state.method, state.url, state.body, state.headers),
        };
        return builder;
      },
    };
    const Parser = {
      unescapeEntities(value) {
        const parsed = Jsoup.parse('<textarea>' + String(value ?? '') + '</textarea>');
        return parsed.selectFirst('textarea')?.text() ?? '';
      },
    };
    const jsoup = state.guarded({
      Jsoup,
      parser:state.guarded({ Parser }, 'org.jsoup.parser'),
      select:state.guarded({ Elements:state.JsoupSelection }, 'org.jsoup.select'),
    }, 'org.jsoup');
    const org = state.guarded({ jsoup }, 'org');
    const Packages = state.guarded({ org }, 'Packages');
    const Java = state.guarded({
      type(name) {
        if (String(name) === 'org.jsoup.Jsoup') return Jsoup;
        throw error('UNSUPPORTED_DEPENDENCY');
      },
    }, 'Java');
    return {
      java:state.guarded(java, 'java'), cookie:state.guarded(cookie, 'cookie'),
      cache:state.guarded(cache, 'cache'), source, book, chapter:bindings.chapter || {},
      nextChapterUrl:bindings.nextChapterUrl || '',
      org, Jsoup, Packages, Java,
    };
  }
export function createCryptoJS() {
    const fromWords = (words, sigBytes = words.length * 4) => {
      const value = {
        words:Array.from(words || [], item => Number(item) | 0),
        sigBytes:size(Number(sigBytes)),
        concat(child) {
          const combined = ScriptBuffer.concat([bytesOf(this), bytesOf(child)]);
          const next = word(combined);
          this.words = next.words;
          this.sigBytes = next.sigBytes;
          return this;
        },
        clamp() {
          const remainder = this.sigBytes % 4;
          if (remainder && this.words.length) {
            const index = this.sigBytes >>> 2;
            this.words[index] &= 0xffffffff << (32 - remainder * 8);
          }
          this.words.length = Math.ceil(this.sigBytes / 4);
          return this;
        },
        clone() { return fromWords(this.words.slice(), this.sigBytes); },
        toString(encoder) {
          const bytes = bytesOf(this);
          if (encoder === CryptoJS.enc.Base64) return bytes.toString('base64');
          if (encoder === CryptoJS.enc.Utf8) return bytes.toString('utf8');
          if (encoder === CryptoJS.enc.Latin1) return bytes.toString('latin1');
          return bytes.toString('hex');
        },
      };
      return value;
    };
    const word = bytes => {
      const input = ScriptBuffer.from(bytes);
      const words = [];
      for (let index = 0; index < input.length; index++) {
        words[index >>> 2] = (words[index >>> 2] || 0) |
          input[index] << (24 - index % 4 * 8);
      }
      return fromWords(words, input.length);
    };
    const bytesOf = value => {
      if (value && Array.isArray(value.words)) {
        const length = size(Number(value.sigBytes ?? value.words.length * 4));
        const output = ScriptBuffer.alloc(length);
        for (let index = 0; index < length; index++) {
          output[index] = value.words[index >>> 2] >>> (24 - index % 4 * 8) & 255;
        }
        return output;
      }
      return typeof value === 'string' ? ScriptBuffer.from(value) : byteView(value);
    };
    const encoder = encoding => ({
      parse:value => word(ScriptBuffer.from(String(value), encoding)),
      stringify:value => bytesOf(value).toString(encoding),
    });
    const hash = algorithm => value =>
      word(ScriptBuffer.from(call('util','digest',[algorithm,bytesOf(value)]),'hex'));
    const hmac = algorithm => (value, key) =>
      word(ScriptBuffer.from(call('util','hmac',[algorithm,bytesOf(key),bytesOf(value),'hex']),'hex'));
    const cipherParameters = bytes => ({
      ciphertext:word(bytes),
      toString(encoder) {
        return encoder?.stringify
          ? encoder.stringify(this.ciphertext)
          : this.ciphertext.toString(CryptoJS.enc.Base64);
      },
    });
    const cipherMode = (key, options = {}) => {
      const bytes = bytesOf(key);
      const mode = options.mode === CryptoJS.mode.ECB ? 'ecb' : 'cbc';
      if (![16, 24, 32].includes(bytes.length)) throw error('UNSUPPORTED_CRYPTO');
      if (options.padding && options.padding !== CryptoJS.pad.Pkcs7) throw error('UNSUPPORTED_CRYPTO');
      const iv = mode === 'ecb' ? ScriptBuffer.alloc(0) : bytesOf(options.iv ?? ScriptBuffer.alloc(16));
      if (mode === 'cbc' && iv.length !== 16) throw error('UNSUPPORTED_CRYPTO');
      return { algorithm:'aes-' + (bytes.length * 8) + '-' + mode, key:bytes, iv };
    };
    const desMode = (key, options = {}) => {
      const bytes = bytesOf(key);
      const mode = options.mode === CryptoJS.mode.CBC ? 'cbc' : 'ecb';
      if (bytes.length !== 8) throw error('UNSUPPORTED_CRYPTO');
      if (options.padding && options.padding !== CryptoJS.pad.Pkcs7) throw error('UNSUPPORTED_CRYPTO');
      const iv = mode === 'ecb' ? ScriptBuffer.alloc(0) : bytesOf(options.iv ?? ScriptBuffer.alloc(8));
      if (mode === 'cbc' && iv.length !== 8) throw error('UNSUPPORTED_CRYPTO');
      return { algorithm:'des-' + mode, key:bytes, iv };
    };
    const CryptoJS = {
      enc:{ Hex:encoder('hex'), Base64:encoder('base64'), Utf8:encoder('utf8'), Latin1:encoder('latin1') },
      lib:{ WordArray:{
        create:(value = [], sigBytes) => Array.isArray(value)
          ? fromWords(value, sigBytes) : word(value),
        random:length => word(call('util','random',[size(length)])),
      } },
      mode:{ CBC:Object.freeze({ name:'CBC' }), ECB:Object.freeze({ name:'ECB' }) },
      pad:{ Pkcs7:Object.freeze({ name:'Pkcs7' }) },
      MD5:hash('md5'),
      SHA1:hash('sha1'),
      SHA256:hash('sha256'),
      SHA512:hash('sha512'),
      HmacMD5:hmac('md5'),
      HmacSHA1:hmac('sha1'),
      HmacSHA256:hmac('sha256'),
      HmacSHA512:hmac('sha512'),
    };
    CryptoJS.AES = {
      encrypt(value, key, options) {
        const mode = cipherMode(key, options);
        return cipherParameters(call('util','aes',[bytesOf(value),mode.algorithm,mode.key,mode.iv]));
      },
      decrypt(value, key, options) {
        const mode = cipherMode(key, options);
        const input = typeof value === 'string'
          ? ScriptBuffer.from(value, 'base64') : bytesOf(value?.ciphertext ?? value);
        return word(call('util','aesDecrypt',[input,mode.algorithm,mode.key,mode.iv]));
      },
    };
    CryptoJS.DES = {
      encrypt(value, key, options) {
        const mode = desMode(key, options);
        return cipherParameters(call('util','des',[bytesOf(value),mode.algorithm,mode.key,mode.iv]));
      },
      decrypt(value, key, options) {
        const mode = desMode(key, options);
        const input = typeof value === 'string'
          ? ScriptBuffer.from(value, 'base64') : bytesOf(value?.ciphertext ?? value);
        return word(call('util','desDecrypt',[input,mode.algorithm,mode.key,mode.iv]));
      },
    };
    return CryptoJS;
  }
export const CryptoJS = createCryptoJS();
globalThis.CryptoJS = CryptoJS;
export const sha1 = value => call('util', 'digest', ['sha1', ScriptBuffer.from(String(value ?? ''))]);
sha1.hex = sha1;
sha1.array = value => Array.from(ScriptBuffer.from(sha1(value), 'hex'));
sha1.arrayBuffer = value => ScriptBuffer.from(sha1(value), 'hex').buffer;
globalThis.sha1 = sha1;
globalThis.crypto = Object.freeze({
    getRandomValues(value) {
      if (!ArrayBuffer.isView(value) || value instanceof DataView || value.byteLength > 65536) {
        throw error('INVALID_ARGUMENT');
      }
      new Uint8Array(value.buffer, value.byteOffset, value.byteLength)
        .set(call('util', 'random', [size(value.byteLength)]));
      return value;
    },
  });
