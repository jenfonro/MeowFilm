import './globals.js';
import './encoding-crypto.js';
import './dom-xpath.js';
import './fetch-cookie.js';
import { state, bridge, native, taskContext, error, errorCode, transfer, call, runTask, capability, callbacksGet, callbacksDelete, callbacks, callbacksEntries, clearTimer, timer, reportError, startupPromises, startupPromisesValues, pendingGet, pendingDelete, pendingEntries, taskBindingsGet, taskBindingsSet, taskBindingsDelete, documentRootsGet, documentRootsSet, documentRootsDelete, objectFreeze, objectEntries, objectKeys, HostFunction, HostProxy, HostPromise, promiseResolve, promiseAllSettled, promiseThen, then, isArray, objectCreate, objectAssign, objectDefineProperty, objectGetOwnPropertyDescriptor, objectGetOwnPropertyNames, arrayMap, arrayFilter, arrayFrom, reflectHas, parse, stringify, sync } from './globals.js';
import { ScriptBuffer, PortableURL, PortableURLSearchParams, CryptoJS, sha1, createJava } from './encoding-crypto.js';
import { createDomScope, NodeHandle, MiniQuery, JsoupSelection } from './dom-xpath.js';
import { PortableAbortController, PortableHeaders, PortableResponse } from './fetch-cookie.js';
state.AsyncFunction = Object.getPrototypeOf(async function(){}).constructor;
state.hydrateValue = hydrateValue;
export function createCommonScope(metadata = {}) {
    const dom = createDomScope();
    const callHandler = (name, ...args) =>
      capability(taskContext(), 'bridge.call', { name:String(name), args });
    const window = globalThis;
    window.window = window;
    window.global = window;
    window.self = window;
    window.navigator = { userAgent:'Mozilla/5.0 MeowfilmSourceRuntime/1' };
    let locationUrl;
    try { locationUrl = new PortableURL(metadata.baseUrl || 'about:blank'); }
    catch (_) { locationUrl = new PortableURL('about:blank'); }
    const location = {
      assign(value) { locationUrl.href = value; },
      replace(value) { locationUrl.href = value; },
      reload() {},
      toString() { return locationUrl.href; },
    };
    for (const name of ['href','protocol','username','password','hostname','port','host',
      'origin','pathname','search','hash']) {
      const descriptor = {
        enumerable:true,
        get() { return locationUrl[name]; },
      };
      if (name !== 'origin') descriptor.set = value => { locationUrl[name] = value; };
      Object.defineProperty(location, name, descriptor);
    }
    window.location = location;
    const performanceOrigin = Date.now();
    window.performance = Object.freeze({ now:() => Date.now() - performanceOrigin });
    window.matchMedia = query => ({
      matches:false,
      media:String(query ?? ''),
      onchange:null,
      addListener() {},
      removeListener() {},
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() { return true; },
    });
    window.addEventListener = () => {};
    window.removeEventListener = () => {};
    window.dispatchEvent = () => true;
    window.Event = class {
      constructor(type) { this.type = String(type); }
      preventDefault() { this.defaultPrevented = true; }
      stopPropagation() {}
    };
    window.CustomEvent = class extends window.Event {
      constructor(type, options = {}) { super(type); this.detail = options.detail; }
    };
    window.flutter_inappwebview = { callHandler };
    window.document = dom.document;
    window.DOMParser = dom.DOMParser;
    window.$ = window.jQuery = dom.dollar;
    return { ...dom, window, callHandler };
  }
export function publishResult(id, value) {
    let result;
    try { result = transfer(value, true); }
    catch (failure) { call('result', id, false, errorCode(failure)); return; }
    // Result normalization already produced a data tree. Only the native
    // boundary still needs to validate its scalars and snapshot byte leaves.
    try { bridge('bridge', ['result', id, true, result]); }
    catch (failure) { call('result', id, false, failure?.code || 'SCRIPT_EXCEPTION'); }
  }
export function hydrateValue(taskId, value) {
    const frames = [];
    const visit = input => {
      if (input instanceof Uint8Array) return ScriptBuffer.from(input);
      if (!input || typeof input !== 'object') return input;
      const array = Array.isArray(input);
      if (!array) {
        const keys = Object.keys(input);
        if (typeof input.__meowMarkup === 'string' &&
            keys.every(key => key === '__meowMarkup' || key === '__meowNodeType')) {
          const parsed = sync(taskId, 'dom.parse', { html:input.__meowMarkup });
          const root = new state.NodeHandle(taskId, parsed.rootId);
          if (Number.isInteger(input.__meowNodeType) && input.__meowNodeType !== 9) {
            return root.childNodes.find(node => node.nodeType === input.__meowNodeType) ?? root;
          }
          return root;
        }
      }
      const output = array ? new Array(input.length) : Object.create(null);
      frames.push({ input, output, array, index:0,
        entries:array ? null : Object.entries(input), length:array ? input.length : 0 });
      return output;
    };
    const output = visit(value);
    while (frames.length) {
      const frame = frames[frames.length - 1];
      if (frame.index === (frame.array ? frame.length : frame.entries.length)) {
        frames.pop(); continue;
      }
      const index = frame.index++;
      if (frame.array && !(index in frame.input)) continue;
      const [key, child] = frame.array ? [index, frame.input[index]] : frame.entries[index];
      frame.output[key] = visit(child);
    }
    return output;
  }
export function compileProtocol(source, names, metadata) {
    createCommonScope(metadata);
    const capture = arrayMap(names, name =>
      stringify(name)+':(typeof '+name+'==="undefined"?undefined:'+name+')').join(',');
    const module = { exports:{} };
    globalThis.module = module;
    globalThis.exports = module.exports;
    const factory = new HostFunction('__meowModule', source + '\n;return {' + capture +
      ',__module:__meowModule.exports};');
    return factory(module);
  }
export function installCatScope() {
    const currentTask = () => taskContext();
    globalThis.req = globalThis.request = async (url, options = {}) =>
      capability(currentTask(), 'cat.request', { url:String(url), options });
    globalThis.post = async (url, options = {}) =>
      capability(currentTask(), 'cat.request', {
        url:String(url), options:{ ...options, method:'POST' },
      });
    globalThis.batchFetch = async requests => Promise.all(Array.from(requests || []).map(request =>
      globalThis.req(request.url || request, request.options || {})));
    globalThis.local = {
      get: key => capability(currentTask(), 'cat.storageGet', { key:String(key) }),
      set: (key, value) => capability(currentTask(), 'cat.storageSet', { key:String(key), value }),
      delete: key => capability(currentTask(), 'cat.storageDelete', { key:String(key) }),
    };
    const catRule = rule => {
      const parts = String(rule ?? '').split('&&').filter(Boolean);
      if (parts[0]?.toLowerCase() === 'body') parts.shift();
      let attribute = '';
      if (parts.length > 1 && /^(?:text|textnodes|html|outerhtml|all|[A-Za-z_:][\w:.-]*)$/i
        .test(parts.at(-1))) attribute = parts.pop();
      return { selector:parts.join(' ') || ':scope', attribute };
    };
    globalThis.pdfa = (html, rule) => {
      const root = html instanceof state.NodeHandle ? html : (() => {
        const owner = currentTask();
        const parsed = sync(owner, 'dom.parse', { html:String(html ?? '') });
        return new state.NodeHandle(owner, parsed.rootId);
      })();
      const { selector } = catRule(rule);
      return selector === ':scope' ? [root] : root.querySelectorAll(selector);
    };
    globalThis.pdfh = (html, rule) => {
      const { attribute } = catRule(rule);
      const values = globalThis.pdfa(html, rule);
      const value = values[0];
      if (!(value instanceof state.NodeHandle)) return String(value ?? '');
      if (!attribute || /^text$/i.test(attribute)) return value.textContent;
      if (/^textnodes$/i.test(attribute)) {
        return sync(value.__taskId, 'dom.text', { nodeId:value.__nodeId, direct:true });
      }
      if (/^html$/i.test(attribute)) return value.innerHTML;
      if (/^(?:outerhtml|all)$/i.test(attribute)) return value.outerHTML;
      return value.getAttribute(attribute) ?? '';
    };
    globalThis.pd = (html, rule, base) => {
      const value = globalThis.pdfh(html, rule);
      try { return new URL(value, base).href; } catch (_) { return value; }
    };
    globalThis.js2Proxy = (_dynamic, _siteType, siteKey, url, headers) =>
      sync(currentTask(), 'cat.virtualUrl', {
        siteKey:String(siteKey || ''), url:String(url || ''), headers:headers || {},
      });
    globalThis.urljoin = globalThis.joinUrl = (base, value) => {
      try { return new URL(String(value ?? ''), String(base ?? '')).href; }
      catch (_) { return String(value ?? ''); }
    };
    globalThis.md5 = value => call('util', 'md5', [ScriptBuffer.from(String(value ?? ''))]);
  }
async function dispatchProtocol(action, payload) {
    if (!state.exportsObject) throw error('SCRIPT_PROTOCOL_ERROR');
    if (state.protocol === 'qysg') {
      const table = {
        search:[payload.keyword ?? payload.key ?? '', payload.page ?? 1],
        info:[payload.bookUrl ?? payload.url ?? ''],
        chapter:[payload.tocUrl ?? payload.url ?? '', payload.bookUrl ?? ''],
        content:[payload.chapterUrl ?? payload.url ?? '', payload.bookUrl ?? ''],
        getfinds:[],
        find:[payload.url ?? '', payload.page ?? 1],
        login:payload.arguments ?? [],
        getloginurl:[],
        imagedecrypt:[payload.url ?? '', payload.body ?? payload.image ?? ''],
        shouldOverrideUrlLoading:[payload.url ?? ''],
        pay:[payload.bookUrl ?? '', payload.url ?? ''],
        gethelp:[],
      };
      const args = table[action];
      if (!args || typeof state.exportsObject[action] !== 'function') throw error('CAPABILITY_UNAVAILABLE');
      return state.exportsObject[action](...args);
    }
    if (state.protocol === 'cat') {
      const spider = state.exportsObject.spider || state.exportsObject;
      const table = {
        init:['init',[payload.ext ?? payload]],
        home:['homeContent',[payload.filter ?? true]],
        homeVideo:['homeVideoContent',[]],
        category:['categoryContent',[payload.id ?? payload.tid ?? '', String(payload.page ?? 1),
          payload.filter ?? false, payload.extend ?? {}]],
        search:['searchContent',[payload.keyword ?? payload.key ?? '', payload.quick ?? false, String(payload.page ?? 1)]],
        detail:['detailContent',[Array.isArray(payload.ids) ? payload.ids : [payload.id ?? payload.url ?? '']]],
        play:['playerContent',[payload.flag ?? '', payload.id ?? payload.url ?? '', payload.vipFlags ?? []]],
        report:['report',[payload]],
        proxy:['proxy',null],
        action:['action',[payload.action ?? '', payload.value ?? null]],
        destroy:['destroy',[]],
      };
      const [method, configuredArgs] = table[action] || [];
      const fn = spider?.[method] || spider?.[action] || state.exportsObject[method] || state.exportsObject[action];
      if (typeof fn !== 'function') throw error('CAPABILITY_UNAVAILABLE');
      const args = action === 'proxy'
        ? fn.length >= 2
          ? [payload.segments ?? payload.params ?? payload, payload.headers ?? {}]
          : [payload]
        : configuredArgs;
      return fn.apply(spider, args);
    }
    throw error('UNSUPPORTED_PROTOCOL');
  }

export const legadoGlobalNames = ['java','cookie','cache','source','book','chapter','org','Jsoup',
    'result','baseUrl','key','page','Packages','Java','JavaImporter',
    'importClass','importPackage'];
let legadoGlobalsInstalled = false;
export const installLegadoGlobals = () => {
    if (legadoGlobalsInstalled) return;
    legadoGlobalsInstalled = true;
    for (const name of legadoGlobalNames) {
      if (objectGetOwnPropertyDescriptor(globalThis, name)?.get) continue;
      objectDefineProperty(globalThis, name, {
        configurable:false,
        get() {
          const current = taskBindingsGet(taskContext());
          if (!current) throw error('STALE_SESSION');
          return current[name];
        },
        set(value) {
          const current = taskBindingsGet(taskContext());
          if (!current) throw error('STALE_SESSION');
          current[name] = value;
        },
      });
    }
  };
state.hydrateValue = hydrateValue;

export const runtime = state.realm = objectFreeze({
    errorCode,
    load(kind, source, metadata) {
      try {
        state.protocol = kind;
        state.observeScriptErrors = metadata?.observeScriptErrors === true;
        if (kind === 'cat') installCatScope();
        if (kind === 'legado') installLegadoGlobals();
        if (kind === 'qysg' && !('toc' in globalThis)) globalThis.toc = undefined;
        state.exportsObject = kind === 'legado'
          ? {}
          : compileProtocol(source, metadata.entries || [], metadata);
        if (kind === 'cat') {
          let spider = state.exportsObject.__meowCat || state.exportsObject.__JS_SPIDER__
            || state.exportsObject.__jsEvalReturn || state.exportsObject.spider || state.exportsObject.Spider || state.exportsObject.rule
            || state.exportsObject.__module?.default || state.exportsObject.__module;
          if (spider === state.exportsObject.__jsEvalReturn) spider = spider();
          if (typeof spider === 'function') {
            const methods = arrayFilter(objectGetOwnPropertyNames(spider.prototype || {}),
              name => name !== 'constructor');
            if (methods.length) spider = new spider();
            else {
              const value = spider();
              if (value && typeof value === 'object') spider = value;
            }
          }
          if (!spider || typeof spider !== 'object') throw error('SCRIPT_PROTOCOL_ERROR');
          state.exportsObject = { ...state.exportsObject, spider };
        }
        const actions = arrayFilter(metadata.actions || [], name => {
          if (kind === 'legado') return true;
          if (kind === 'cat') {
            const methods = {
              init:'init', home:'homeContent', homeVideo:'homeVideoContent',
              category:'categoryContent', search:'searchContent', detail:'detailContent',
              play:'playerContent', report:'report', proxy:'proxy', action:'action', destroy:'destroy',
            };
            return typeof state.exportsObject.spider?.[methods[name]] === 'function'
              || typeof state.exportsObject.spider?.[name] === 'function'
              || typeof state.exportsObject[methods[name]] === 'function'
              || typeof state.exportsObject[name] === 'function';
          }
          return typeof state.exportsObject[name] === 'function';
        });
        const announce = () => {
          const waiting = arrayFrom(startupPromisesValues());
          if (waiting.length) {
            then(promiseAllSettled(waiting), announce, failure => {
              reportError(0, failure);
              call('startupFailure', errorCode(failure));
            });
            return;
          }
          then(promiseResolve(), () => {
            if (startupPromises.size) announce();
            else call('ready', { actions });
          });
        };
        announce();
      } catch (failure) {
        reportError(0, failure);
        call('startupFailure', errorCode(failure));
      }
    },
    invoke(id, action, payload) {
      runTask(id, () => then(then(promiseResolve(), () =>
        dispatchProtocol(action, payload)),
        value => publishResult(id, value),
        failure => { reportError(id, failure); call('result', id, false, errorCode(failure)); },
      ));
    },
    evaluate(id, source, inputBindings) {
      runTask(id, () => then(then(promiseResolve(), async () => {
        const bindings = state.hydrateValue(id, inputBindings);
        const dom = createDomScope();
        const built = createJava(id, bindings, dom);
        const scope = objectAssign(objectCreate(null), bindings, built, {
          JavaImporter:function(){ throw error('UNSUPPORTED_DEPENDENCY'); },
          importClass:function(){ throw error('UNSUPPORTED_DEPENDENCY'); },
          importPackage:function(){ throw error('UNSUPPORTED_DEPENDENCY'); },
          Buffer:ScriptBuffer, CryptoJS, DOMParser:dom.DOMParser, console:globalThis.console,
        });
        installLegadoGlobals();
        taskBindingsSet(id, scope);
        // Capture undeclared writes inside the per-request scope instead of leaking onto shared globalThis.
        const sandboxScope = new HostProxy(scope, {
          has(target, prop) {
            if (prop === Symbol.unscopables) return false;
            return reflectHas(target, prop) || (typeof prop === 'string' && !reflectHas(globalThis, prop));
          },
          get(target, prop) {
            return target[prop];
          },
          set(target, prop, value) {
            target[prop] = value;
            return true;
          },
        });
        try {
          const fn = new state.AsyncFunction('scope', 'with(scope){\n' + source + '\n}');
          return await fn.call(scope, sandboxScope);
        } finally {
          taskBindingsDelete(id);
        }
      }),
        value => publishResult(id, value),
        failure => { reportError(id, failure); call('result', id, false, errorCode(failure)); },
      ));
    },
    settle(id, ok, value) {
      const item = pendingGet(id);
      if (!item) return;
      pendingDelete(id);
      runTask(item.taskId, () => {
        if (ok) item.resolve(state.hydrateValue(item.taskId, value));
        else item.reject(error(value));
      });
      call('callbackDone', id);
    },
    callback(id) {
      const item = callbacksGet(id);
      if (!item) return;
      if (!item.repeat) callbacksDelete(id);
      runTask(item.taskId, () => then(then(promiseResolve(), () => item.fn(...item.args)),
        () => call('callbackDone', id),
        failure => { reportError(item.taskId, failure); call('callbackFailure', id, errorCode(failure)); },
      ));
    },
    timerCount() { return callbacks.size; },
    releaseTask(id) {
      documentRootsDelete(id);
      taskBindingsDelete(id);
      for (const [key, item] of pendingEntries()) if (item.taskId === id) pendingDelete(key);
      for (const [key, item] of callbacksEntries()) if (item.taskId === id) clearTimer(key);
    },
  });
