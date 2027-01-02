import { isDomNode, parseMarkup } from './dom.js';
import { contentBlocks, resolveContentImages } from './content.js';
import { base64ToBytes } from './capabilities.js';
import {
  parseMaybeJSON as parseJSON, resolveAbsoluteUrl as absolute,
  sourceFault, sourceObject, sourceRequire, sourceSafeError,
} from './errors.js';
import {
  normalizeBook, parseRuleObject, readRuleString, readRuleValues,
  splitLeadingRuleFlag, splitLegadoUrl,
} from './rules.js';

const textEncoder = new TextEncoder();
const TOC_PAGE_CONCURRENCY = 5;
const DYNAMIC_SCRIPT_RE = /@(?:js|webjs):|<(?:js|webjs)>|\{\{/i;
const TOC_STATEFUL_DIRECTIVE_RE = /@(?:put|get|webjs):|<webjs>/i;
const TOC_INIT_DYNAMIC_RE = /@(?:put|get|js|webjs):|<(?:js|webjs)>|\{\{/i;
const TOC_STATEFUL_SCRIPT_RE = /\b(?:java\.(?:put|get|getVariable|putMemory|getFromMemory|setCookie|removeCookie|clearCookie|ajax|aJax|ajaxAll|head|post|postForm|postJson|fetch|connect|connectUrl|startBrowser|startBrowserAwait|showBrowser|openUrl|getVerificationCode|webView|webViewGetSource|webViewGetOverrideUrl)|book\.(?:putVariable|setVariable|getVariable)|source\.(?:put|get|setVariable|putVariable|getVariable|putLoginInfo|removeLoginInfo|putLoginHeader|removeLoginHeader)|cache\.(?:put|get|delete|remove|putMemory|getFromMemory|deleteMemory)|cookie\.(?:setCookie|removeCookie)|Jsoup\.connect|(?:globalThis|window|self)\.fetch)\b|(?:^|[^\w$.])fetch\s*\(/i;
const standardActions = Object.freeze([
  'search',
  'exploreKinds',
  'explore',
  'bookInfo',
  'toc',
  'content',
  'loginStatus',
  'login',
  'image',
  'payAction',
]);

function objectOrEmpty(value) {
  return parseRuleObject(value);
}

function itemObject(value) {
  const parsed = parseJSON(value);
  return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
}

export function parseLegadoRequestParts(value) {
  if (value && typeof value === 'object' && !Array.isArray(value)) {
    return { url: String(value.url ?? ''), options: { ...value } };
  }
  const { basePart, options } = splitLegadoUrl(value);
  return { url: basePart, options };
}

function resolveLegadoUrl(value, baseUrl) {
  const { basePart, suffixPart } = splitLegadoUrl(value);
  if (!basePart) return '';
  const resolved = absolute(basePart, baseUrl);
  return resolved ? `${resolved}${suffixPart}` : String(value ?? '').trim();
}

function text(value) {
  if (value === null || value === undefined) return '';
  if (typeof value === 'object' && !isDomNode(value)) return JSON.stringify(value);
  return String(value);
}

function enabled(value) {
  if (typeof value === 'string') return !['', '0', 'false', 'null', 'undefined']
    .includes(value.trim().toLowerCase());
  return Boolean(value);
}

function scriptBody(value) {
  let script = String(value ?? '').trim();
  if (/^@js:/i.test(script)) script = script.slice(4);
  else if (/^<js>/i.test(script) && /<\/js>$/i.test(script)) {
    script = script.replace(/^<js>/i, '').replace(/<\/js>$/i, '');
  }
  return script.trim();
}

function hasDynamicRequestTemplate(value) {
  if (typeof value !== 'string') return false;
  if (/^(?:@js:|<js>)/i.test(value.trim())) return true;
  for (const match of value.matchAll(/\{\{([\s\S]*?)\}\}/g)) {
    const expression = match[1].trim();
    if (expression !== 'key' && expression !== 'page') return true;
  }
  return false;
}

function renderStaticTemplate(value, payload) {
  if (value && typeof value === 'object') return value;
  const source = String(value ?? '');
  const matches = [...source.matchAll(/\{\{([\s\S]*?)\}\}/g)];
  if (!matches.length) return source;
  let output = '', cursor = 0;
  for (const match of matches) {
    output += source.slice(cursor, match.index);
    const expression = match[1].trim();
    if (expression === 'key') output += String(payload.keyword ?? payload.key ?? '');
    else if (expression === 'page') output += String(payload.page ?? 1);
    cursor = match.index + match[0].length;
  }
  return output + source.slice(cursor);
}

function staticTocRequestDescriptor(template, baseUrl, payload, sourceUrl) {
  if ((!template || typeof template !== 'object') && hasDynamicRequestTemplate(template)) return null;
  const rendered = renderStaticTemplate(template, payload);
  const { url, options } = parseLegadoRequestParts(rendered);
  if (!url || options.js ||
      (typeof options.body === 'string' && hasDynamicRequestTemplate(options.body)) ||
      enabled(options.webView ?? options.webview)) {
    return null;
  }
  const method = String(options.method ?? (options.body === undefined ? 'GET' : 'POST')).toUpperCase();
  const resolvedBase = baseUrl ?? payload.baseUrl ?? payload.bookUrl ?? sourceUrl;
  const requestUrl = absolute(url, resolvedBase);
  if (!requestUrl) return null;
  return { requestIdentity: `${method}:${requestUrl}` };
}

function canConcurrentlyFetchToc(tocRule, sourceHeader, library) {
  if (typeof sourceHeader === 'string' && hasDynamicRequestTemplate(sourceHeader)) return false;
  if (tocRule.init && TOC_INIT_DYNAMIC_RE.test(String(tocRule.init))) return false;
  let hasScript = false;
  for (const key of ['chapterList', 'chapterName', 'chapterUrl', 'isVolume', 'isVip', 'isPay',
    'updateTime', 'chapterInfo', 'nextTocUrl']) {
    const raw = tocRule[key];
    if (raw === undefined || raw === null || raw === '') continue;
    const rule = String(raw);
    if (TOC_STATEFUL_DIRECTIVE_RE.test(rule)) return false;
    if (DYNAMIC_SCRIPT_RE.test(rule)) {
      if (TOC_STATEFUL_SCRIPT_RE.test(rule)) return false;
      hasScript = true;
    }
  }
  if (hasScript && library) {
    if (library.startsWith('{') || TOC_STATEFUL_SCRIPT_RE.test(library)) return false;
  }
  return true;
}

export class LegadoAdapter {
  constructor({ source, kernel, limits, importedProtocol }) {
    Object.assign(this, { source, kernel, limits, importedProtocol });
    // Discovery does not reject an unconsumed malformed rule. Its action
    // reports the parse failure when invoked.
    let content;
    try { content = parseRuleObject(source.ruleContent); } catch { /* Deferred to the selected action. */ }
    const available = [];
    if (source.searchUrl) available.push('search');
    if (source.exploreUrl) available.push('exploreKinds', 'explore');
    if (source.ruleBookInfo) available.push('bookInfo');
    if (source.ruleToc) available.push('toc');
    if (content?.content || content === undefined && source.ruleContent !== undefined) available.push('content');
    available.push('loginStatus');
    if (source.loginUrl || source.loginUi || source.bookSourceUrl) available.push('login');
    if (content?.payAction || content === undefined && source.ruleContent !== undefined) available.push('payAction');
    available.push('image');
    this.actions = Object.freeze(standardActions.filter(action => available.includes(action)));
  }

  get searchRule() { return parseRuleObject(this.source.ruleSearch); }
  get exploreRule() { return parseRuleObject(this.source.ruleExplore); }
  get bookInfoRule() { return parseRuleObject(this.source.ruleBookInfo); }
  get tocRule() { return parseRuleObject(this.source.ruleToc); }
  get contentRule() { return parseRuleObject(this.source.ruleContent); }

  async start() {
    const configured = String(this.source.jsLib ?? '').trim();
    this.library = configured;
    // Rule engines are created lazily: most sources never execute JS.
  }

  ensureSandbox() {
    return this.sandboxPromise ??= (async () => {
      let library = this.library;
      if (library.startsWith('{')) {
        let mapping;
        try { mapping = JSON.parse(library); } catch { /* Inline script. */ }
        if (mapping && typeof mapping === 'object' && !Array.isArray(mapping)) {
          const urls = Object.values(mapping)
            .filter(url => typeof url === 'string' && /^https?:\/\//i.test(url));
          const pending = new Map();
          const responses = await Promise.all(urls.map(url => {
            const key = absolute(url);
            let work = pending.get(key);
            if (!work) {
              work = this.kernel.startupText({ kind: 'legado.jsLib', url });
              pending.set(key, work);
            }
            return work;
          }));
          library = responses.map(response => response.data).join('\n;\n');
        }
      }
      this.library = library;
      await this.kernel.loadSandbox('legado', '', { entries: [], actions: this.actions });
      if (this.kernel.metadata.persistentSource) await this.kernel.restoreSourceValues();
    })();
  }

  bindings(payload = {}, extra = {}) {
    return {
      source: this.source,
      book: payload.book ?? {},
      chapter: payload.chapter ?? {},
      result: extra.result ?? payload.result ?? '',
      baseUrl: extra.baseUrl ?? payload.baseUrl ?? payload.url ?? this.source.bookSourceUrl ?? '',
      key: payload.keyword ?? payload.key ?? '',
      page: payload.page ?? 1,
      nextChapterUrl: payload.nextChapterUrl ?? '',
      ...extra,
    };
  }

  async evaluate(code, payload, invocation, extra = {}) {
    await this.ensureSandbox();
    const script = scriptBody(code);
    sourceRequire(script.length > 0, 'UNSUPPORTED_RULE');
    const library = this.library;
    return this.kernel.evaluateScript(
      library ? `${library}\n${script}` : script,
      this.bindings(payload, extra),
      invocation,
      {
        transform: {
          asyncRootMethods: {
            java: [
              'ajax', 'aJax', 'ajaxAll', 'connect', 'connectUrl', 'get', 'head', 'post',
              'postForm', 'postJson', 'fetch', 'startBrowser', 'startBrowserAwait',
              'showBrowser', 'openUrl', 'getVerificationCode',
              'webView', 'webViewGetOverrideUrl', 'webViewGetSource',
              'getCookie', 'setCookie', 'removeCookie', 'clearCookie',
            ],
            cookie: ['getCookie', 'getKey', 'setCookie', 'removeCookie'],
            cache: ['get', 'put', 'delete', 'remove'],
            source: [
              'getLoginInfo', 'getLoginInfoMap', 'putLoginInfo', 'removeLoginInfo',
              'getLoginHeader', 'getLoginHeaderMap', 'putLoginHeader', 'removeLoginHeader',
            ],
          },
          asyncChainMethods: {
            'Jsoup.connect': ['get', 'post', 'execute'],
          },
        },
      },
    );
  }

  async render(value, payload, invocation, extra = {}) {
    if (value && typeof value === 'object') return value;
    const source = String(value ?? '');
    if (/^(?:@js:|<js>)/i.test(source.trim())) {
      return this.evaluate(source, payload, invocation, extra);
    }
    const matches = [...source.matchAll(/\{\{([\s\S]*?)\}\}/g)];
    if (!matches.length) return source;
    let output = '', cursor = 0;
    for (const match of matches) {
      output += source.slice(cursor, match.index);
      const expression = match[1].trim();
      if (expression === 'key') output += String(payload.keyword ?? payload.key ?? '');
      else if (expression === 'page') output += String(payload.page ?? 1);
      else output += text(await this.evaluate(expression, payload, invocation, extra));
      cursor = match.index + match[0].length;
    }
    return output + source.slice(cursor);
  }

  ruleContext(payload, invocation, extra = {}) {
    const bindings = this.bindings(payload, extra);
    return {
      ...bindings,
      evaluateScript: (code, next) => this.evaluate(code, payload, invocation, {
        ...bindings, ...next,
      }),
      evaluateWeb: (code, content) => this.kernel.capability('legado.web', {
        mode: 'rule',
        script: String(code),
        html: typeof content === 'string' ? content : text(content),
        url: String(bindings.baseUrl ?? ''),
      }, this.kernel.invocationContext(invocation)),
      getVariable: key => this.kernel.ruleVariableGet(key, invocation.id),
      setVariable: (key, value) => this.kernel.ruleVariableSet(key, value, invocation.id),
    };
  }

  async headers(payload, invocation) {
    sourceRequire(this.source.header === undefined || typeof this.source.header === 'string' ||
      this.source.header && typeof this.source.header === 'object' && !Array.isArray(this.source.header), 'UNSUPPORTED_RULE');
    const rendered = await this.render(this.source.header === undefined ? {} : this.source.header, payload, invocation);
    return objectOrEmpty(rendered);
  }

  async request(template, payload, invocation, extra = {}, requestedPages) {
    const rendered = await this.render(template, payload, invocation, extra);
    let { url, options } = parseLegadoRequestParts(rendered);
    if (options.js) {
      const result = await this.evaluate(options.js, payload, invocation, {
        ...extra, result: url,
      });
      if (typeof result === 'string' && result) url = result;
    }
    const body = options.body === undefined
      ? undefined : await this.render(options.body, payload, invocation, extra);
    const method = String(options.method ?? (body === undefined ? 'GET' : 'POST')).toUpperCase();
    const bodylessGet = body === undefined && method === 'GET';
    const headers = {
      ...await this.headers(payload, invocation),
      ...objectOrEmpty(options.headers),
    };
    const baseUrl = extra.baseUrl ?? payload.baseUrl ?? payload.bookUrl ??
      this.source.bookSourceUrl;
    sourceRequire(url, 'INVALID_ARGUMENT');
    const requestUrl = absolute(url, baseUrl);
    const pureWebView = enabled(options.webView ?? options.webview) &&
      !extra.webJs && !options.sourceRegex && !options.overrideUrlRegex && !extra.sourceRegex;
    if (requestedPages && !extra.skipRequestedPages) {
      // A page URL is the unit of fallback/retry identity.  Do not issue the
      // same URL repeatedly merely because rendered headers differ.
      const identity = `${method}:${requestUrl}`;
      if (requestedPages.has(identity)) return null;
      requestedPages.add(identity);
    }
    const webRequest = async () => {
      const value = await this.kernel.capability('legado.web', {
        mode: 'request',
        url: requestUrl,
        ...(options.method === undefined ? {} : { method: options.method }),
        headers,
        ...(body === undefined ? {} : { body }),
        sourceRegex: options.sourceRegex ?? '',
        overrideUrlRegex: options.overrideUrlRegex ?? '',
        ...(extra.webJs ? { script: String(extra.webJs) } : {}),
        ...(extra.sourceRegex ? { sourceRegex: String(extra.sourceRegex) } : {}),
      }, this.kernel.invocationContext(invocation));
      if (value && typeof value === 'object') {
        const statusCode = Number(value.statusCode ?? value.status ?? 200);
        return {
          statusCode,
          statusMessage: String(value.statusMessage ?? value.statusText ?? ''),
          headers: objectOrEmpty(value.headers),
          url: String(value.url ?? requestUrl),
          body: value.body instanceof Uint8Array ? value.body
            : textEncoder.encode(String(value.data ?? value.html ?? value.body ?? '')),
          data: String(value.data ?? value.html ?? value.body ?? ''),
          encoding: String(value.encoding ?? 'utf-8'),
          bodylessGet, silentWebEligible: false,
        };
      }
      return {
        statusCode: 200,
        statusMessage: '',
        headers: {},
        url: requestUrl,
        body: textEncoder.encode(String(value ?? '')),
        data: String(value ?? ''),
        encoding: 'utf-8',
        bodylessGet, silentWebEligible: false,
      };
    };
    if (enabled(options.webView ?? options.webview) || extra.webJs) {
      if (pureWebView && !extra.forceWeb) {
        const cookie = await this.kernel.capability('legado.cookieGet', { url: requestUrl },
          this.kernel.invocationContext(invocation));
        if (cookie) {
          try {
            const quick = await this.kernel.http.request({ url: requestUrl, method: options.method,
              headers, body, contentType: options.contentType, charset: options.charset,
              responseEncoding: options.charset, timeout: options.timeout, followRedirects: options.followRedirects },
            this.kernel.invocationContext(invocation));
            if (quick.statusCode >= 200 && quick.statusCode < 300 && quick.statusCode !== 202) {
              return { ...quick, bodylessGet, silentWebEligible: true };
            }
          } catch { /* Silent WebView below is the prescribed fallback. */ }
        }
      }
      return webRequest();
    }
    const response = await this.kernel.http.request({
      url: requestUrl, method: options.method, headers, body,
      contentType: options.contentType, charset: options.charset,
      responseEncoding: options.charset, timeout: options.timeout,
      followRedirects: options.followRedirects,
    }, this.kernel.invocationContext(invocation));
    sourceRequire(response.statusCode >= 200 && response.statusCode < 300, 'HTTP_ERROR');
    return { ...response, bodylessGet };
  }

  async values(rule, content, payload, invocation, extra = {}) {
    if (!rule) return [];
    return readRuleValues(rule, content, this.ruleContext(payload, invocation, extra));
  }

  async string(rule, content, payload, invocation, extra = {}, options) {
    if (!rule) return '';
    return readRuleString(rule, content, this.ruleContext(payload, invocation, extra), options);
  }

  async list(rule, content, payload, invocation, extra = {}) {
    if (rule) return this.values(rule, content, payload, invocation, extra);
    const parsed = parseJSON(content);
    sourceRequire(Array.isArray(parsed), 'SCRIPT_PROTOCOL_ERROR');
    return parsed;
  }

  async initialized(rule, content, payload, invocation, extra = {}) {
    if (!rule?.init) return content;
    const values = await this.values(rule.init, content, payload, invocation, extra);
    if (!values.length) return content;
    return values.length === 1 ? values[0] : values;
  }

  async book(item, rule, payload, invocation, baseUrl) {
    const fallback = itemObject(item);
    const read = async (name, options) => rule[name]
      ? this.string(rule[name], item, payload, invocation, { baseUrl }, options)
      : text(fallback[name] ?? fallback[name === 'latestChapterTitle' ? 'lastChapter' : name]);
    const result = normalizeBook({
      name: await read('name'),
      author: await read('author'),
      kind: await read('kind'),
      coverUrl: await read('coverUrl', { url: true }),
      intro: await read('intro', { html: true }),
      bookUrl: await read('bookUrl', { url: true }),
      tocUrl: await read('tocUrl', { url: true }),
      wordCount: await read('wordCount'),
      latestChapterTitle: await read('lastChapter'),
      type: fallback.type,
      variable: fallback.variable,
    }, this.source);
    result.bookUrl = resolveLegadoUrl(result.bookUrl || fallback.url, baseUrl);
    result.tocUrl = resolveLegadoUrl(result.tocUrl || result.bookUrl, baseUrl);
    result.coverUrl = resolveLegadoUrl(result.coverUrl, baseUrl);
    result.variable = this.kernel.variableValue(invocation.id) ?? fallback.variable ?? result.variable;
    return result;
  }

  async books(rule, response, payload, invocation) {
    const baseUrl = response.url;
    const content = await this.initialized(rule, response.data, payload, invocation, { baseUrl });
    const list = await this.list(rule.bookList, content, payload, invocation, { baseUrl });
    if (!list.length && rule.bookList && !rule.init &&
        !/@(?:js|webjs):|<(?:js|webjs)>|\{\{|@get:/i.test(String(rule.bookList)) &&
        response.statusCode === 202) {
      const contentType = Object.entries(response.headers)
        .find(([name]) => name.toLowerCase() === 'content-type')?.[1];
      if (/^text\/html(?:\s*;|$)/i.test(String(contentType ?? '').trim())) {
        const document = parseMarkup(response.data);
        const body = document.querySelector('body');
        const scriptOnly = body && [...body.childNodes].every(node =>
          node.nodeType === 8 || node.nodeType === 3 && !node.textContent.trim() ||
          node.nodeType === 1 && ['SCRIPT', 'STYLE'].includes(node.nodeName));
        const executable = [...document.querySelectorAll('script')].some(script => {
          const type = (script.getAttribute('type') ?? '').trim();
          return (!type || /^(?:module|(?:text|application)\/(?:javascript|ecmascript))$/i.test(type)) &&
            Boolean(script.getAttribute('src')?.trim() || script.textContent.trim());
        });
        sourceRequire(!(scriptOnly && executable), 'WEB_INTERACTION_REQUIRED');
      }
    }
    const results = [];
    if (!list.length) return results;
    const variables = this.kernel.ruleVariables(invocation.id);
    const state = this.kernel.invocations.get(invocation.id);
    if (!state) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
    let consumable = 0;
    try {
      for (const item of list) {
        if (invocation.signal.aborted) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
        const parsed = parseJSON(item);
        if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) continue;
        consumable++;
        state.variables = new Map(variables);
        const book = await this.book(item, rule, payload, invocation, baseUrl);
        if (book.name || book.bookUrl) results.push(book);
      }
    } finally {
      state.variables = variables;
    }
    sourceRequire(consumable > 0, 'SCRIPT_PROTOCOL_ERROR');
    return results;
  }

  async search(payload, invocation) {
    sourceRequire(typeof payload.keyword === 'string' || typeof payload.key === 'string');
    let response = await this.request(this.source.searchUrl, payload, invocation);
    let books = await this.books(this.searchRule, response, payload, invocation);
    if (!books.length && response.silentWebEligible) {
      response = await this.request(this.source.searchUrl, payload, invocation,
        { forceWeb: true, skipRequestedPages: true });
      books = await this.books(this.searchRule, response, payload, invocation);
    }
    return {
      books,
      page: Number(payload.page ?? 1),
      url: response.url,
    };
  }

  async exploreKinds(payload, invocation) {
    let value = await this.render(this.source.exploreUrl ?? '', {
      ...payload, page: payload.page ?? 1,
    }, invocation);
    value = parseJSON(value);
    let items;
    if (Array.isArray(value)) items = value;
    else {
      sourceRequire(typeof value === 'string', 'SCRIPT_PROTOCOL_ERROR');
      items = value.split(/\r?\n/).filter(line => line.trim()).map(line => {
        const separator = line.indexOf('::');
        return separator < 0 ? null : {
          title: line.slice(0, separator), url: line.slice(separator + 2),
        };
      });
    }
    const kinds = [];
    for (const item of items) {
      if (!item || typeof item !== 'object' || Array.isArray(item)) continue;
      const title = item.title ?? item.name ?? '', url = item.url ?? '';
      if (typeof title !== 'string' || typeof url !== 'string' || !title && !url) continue;
      kinds.push({
        title, url,
        style: item.style && typeof item.style === 'object' ? item.style : {},
      });
    }
    sourceRequire(!items.length || kinds.length, 'SCRIPT_PROTOCOL_ERROR');
    return { kinds };
  }

  async explore(payload, invocation) {
    const template = payload.url ?? this.source.exploreUrl;
    sourceRequire(typeof template === 'string' && template.length > 0);
    let response = await this.request(template, payload, invocation);
    let books = await this.books(this.exploreRule, response, payload, invocation);
    if (!books.length && response.silentWebEligible) {
      response = await this.request(template, payload, invocation,
        { forceWeb: true, skipRequestedPages: true });
      books = await this.books(this.exploreRule, response, payload, invocation);
    }
    return {
      books,
      page: Number(payload.page ?? 1),
      url: response.url,
    };
  }

  async bookInfo(payload, invocation) {
    const bookUrl = String(payload.bookUrl ?? payload.url ?? '');
    sourceRequire(bookUrl);
    this.kernel.ruleVariables(invocation.id);
    const response = await this.request(bookUrl, payload, invocation, { baseUrl: bookUrl });
    const base = { ...(payload.book ?? {}), bookUrl };
    const content = await this.initialized(this.bookInfoRule, response.data, payload, invocation, {
      baseUrl: response.url,
    });
    const parsed = await this.book(content, this.bookInfoRule, {
      ...payload, book: base,
    }, invocation, response.url);
    const book = { ...base };
    for (const [key, value] of Object.entries(parsed)) {
      if (typeof value !== 'string' || value !== '' || book[key] === undefined || book[key] === '') {
        book[key] = value;
      }
    }
    book.bookUrl = bookUrl;
    book.tocUrl ||= book.bookUrl;
    if (book.tocUrl === response.url || book.tocUrl === bookUrl) book.tocHtml = response.data;
    book.variable = this.kernel.variableValue(invocation.id);
    return { book, url: response.url };
  }

  async toc(payload, invocation) {
    const book = { ...(payload.book ?? {}) };
    payload = { ...payload, book };
    const originalTocUrl = String(payload.tocUrl ?? book.tocUrl ?? payload.bookUrl ?? payload.url ?? '');
    let initialUrl = originalTocUrl;
    sourceRequire(initialUrl);
    this.kernel.ruleVariables(invocation.id);
    let transientTocHtml = book.tocHtml;
    delete book.tocHtml;
    if (this.tocRule.preUpdateJs) {
      const updated = await this.evaluate(
        `(async () => { ${scriptBody(this.tocRule.preUpdateJs)}\n; return JSON.stringify(book); })()`,
        payload, invocation, { baseUrl: initialUrl });
      Object.assign(book, itemObject(updated));
      delete book.tocHtml;
      initialUrl = String(book.tocUrl ?? initialUrl);
      if (initialUrl !== originalTocUrl) transientTocHtml = undefined;
    }
    const {
      rule: chapterListRule,
      reverse: reverseFromRule,
    } = this.tocRule.chapterList
      ? splitLeadingRuleFlag(this.tocRule.chapterList)
      : { rule: '', reverse: false };
    const queue = [{ template: initialUrl, baseUrl: payload.bookUrl ?? this.source.bookSourceUrl }];
    const chapters = [];
    const requestedPages = new Set();
    const processedPages = new Set();
    const extractedChapterUrls = new Set();
    let firstPage = true;
    const processPage = async response => {
      if (!response) return;
      if (response.bodylessGet) {
        if (processedPages.has(response.url)) return;
        processedPages.add(response.url);
      }
      const content = await this.initialized(this.tocRule, response.data, payload, invocation, {
        baseUrl: response.url,
      });
      const items = await this.list(chapterListRule, content, payload, invocation, {
        baseUrl: response.url,
      });
      const state = this.kernel.invocations.get(invocation.id);
      if (!state) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
      const baseVariables = state.variables;
      const pageChapterUrls = new Set();
      try {
        for (const item of items) {
          if (invocation.signal.aborted) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
          sourceRequire(item !== null && item !== undefined, 'INVALID_RESPONSE');
          state.variables = new Map(baseVariables);
          const fallback = itemObject(item);
          const chapter = { index: chapters.length, bookUrl: payload.bookUrl ?? '',
            baseUrl: response.url };
          const itemPayload = { ...payload, chapter };
          const read = async key => this.tocRule[key]
            ? this.string(this.tocRule[key], item, itemPayload, invocation, { baseUrl: response.url })
            : fallback[key];
          const isVolume = enabled(await read('isVolume'));
          const isVip = enabled(await read('isVip'));
          const isPay = enabled(await read('isPay'));
          const name = this.tocRule.chapterName
            ? await this.string(this.tocRule.chapterName, item, itemPayload, invocation, { baseUrl: response.url })
            : text(fallback.name ?? fallback.title);
          const updateTime = text(await read(this.tocRule.updateTime ? 'updateTime' : 'chapterInfo') ??
            fallback.updateTime ?? fallback.time);
          let chapterUrl = this.tocRule.chapterUrl
            ? await this.string(this.tocRule.chapterUrl, item, itemPayload, invocation,
              { baseUrl: response.url })
            : text(fallback.chapterUrl ?? fallback.url ?? fallback.chapterId);
          if (isDomNode(item)) {
            if ((!name && !chapterUrl) || (!chapterUrl && !isVolume && Boolean(this.tocRule.chapterUrl))) continue;
          } else {
            sourceRequire(Boolean(name || chapterUrl), 'INVALID_RESPONSE');
          }
          if (!chapterUrl) chapterUrl = isVolume ? `${name}${chapter.index}` : response.url;
          else if (!isVolume || !chapterUrl.startsWith(name)) chapterUrl = resolveLegadoUrl(chapterUrl, response.url);
          if (!name && !chapterUrl) continue;
          if (chapterUrl) {
            pageChapterUrls.add(chapterUrl);
            extractedChapterUrls.add(chapterUrl);
          }
          chapters.push({
            ...chapter,
            name,
            title: name,
            chapterUrl,
            url: chapterUrl,
            isPay,
            isVip,
            isVolume,
            updateTime,
            time: updateTime,
            tag: text(fallback.tag),
            variable: this.kernel.variableValue(invocation.id),
          });
        }
      } finally {
        state.variables = baseVariables;
      }
      if (this.tocRule.nextTocUrl) {
        const next = await this.values(this.tocRule.nextTocUrl, content, payload, invocation,
          { baseUrl: response.url });
        for (const value of next.flatMap(value => typeof value === 'string' ? value.split(/\r?\n/) : [value])) {
          const template = text(value);
          const nextUrl = resolveLegadoUrl(template, response.url);
          if (nextUrl && !processedPages.has(nextUrl) &&
              !pageChapterUrls.has(nextUrl) && !extractedChapterUrls.has(nextUrl)) {
            queue.push({ template, baseUrl: response.url });
          }
        }
      }
    };
    const runSinglePage = async ({ template, baseUrl }) => {
      const url = resolveLegadoUrl(template, baseUrl);
      if (processedPages.has(url)) return;
      const response = firstPage && transientTocHtml &&
          resolveLegadoUrl(book.tocUrl ?? payload.bookUrl, payload.bookUrl) === url
        ? { data: transientTocHtml, url, bodylessGet: true }
        : await this.request(template, payload, invocation, { baseUrl }, requestedPages);
      firstPage = false;
      transientTocHtml = undefined;
      await processPage(response);
    };
    while (queue.length) {
      if (invocation.signal.aborted) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
      if (firstPage || queue.length === 1 ||
          !canConcurrentlyFetchToc(this.tocRule, this.source.header, this.library)) {
        await runSinglePage(queue.shift());
        continue;
      }
      const batch = [];
      const batchUrls = new Set();
      const batchIdentities = new Set();
      while (queue.length) {
        const entry = queue[0];
        const url = resolveLegadoUrl(entry.template, entry.baseUrl);
        if (processedPages.has(url) || extractedChapterUrls.has(url) || batchUrls.has(url)) {
          queue.shift();
          continue;
        }
        const desc = staticTocRequestDescriptor(entry.template, entry.baseUrl, payload, this.source.bookSourceUrl);
        if (!desc) break;
        if (requestedPages.has(desc.requestIdentity) || batchIdentities.has(desc.requestIdentity)) {
          queue.shift();
          continue;
        }
        queue.shift();
        batchUrls.add(url);
        batchIdentities.add(desc.requestIdentity);
        batch.push({ ...entry, url });
      }
      if (batch.length === 0) {
        if (queue.length) await runSinglePage(queue.shift());
        continue;
      }
      if (batch.length === 1) {
        await runSinglePage(batch[0]);
        continue;
      }
      const batchController = new AbortController();
      const onAbort = () => batchController.abort(invocation.signal.reason);
      if (invocation.signal.aborted) batchController.abort(invocation.signal.reason);
      else invocation.signal.addEventListener('abort', onAbort, { once: true });
      const batchInvocation = { ...invocation, signal: batchController.signal };
      const results = new Array(batch.length);
      let firstError = null;
      let cursor = 0;
      const workerCount = Math.min(TOC_PAGE_CONCURRENCY, batch.length);
      try {
        await Promise.all(Array.from({ length: workerCount }, async () => {
          while (cursor < batch.length && !batchController.signal.aborted) {
            const index = cursor++;
            const item = batch[index];
            try {
              results[index] = await this.request(
                item.template,
                payload,
                batchInvocation,
                { baseUrl: item.baseUrl },
                requestedPages,
              );
            } catch (error) {
              if (!firstError && !batchController.signal.aborted) {
                firstError = error;
                batchController.abort(error);
              }
              return;
            }
          }
        }));
      } finally {
        invocation.signal.removeEventListener('abort', onAbort);
      }
      if (invocation.signal.aborted) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
      if (firstError) throw firstError;
      for (let index = 0; index < batch.length; index++) {
        if (invocation.signal.aborted) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
        const item = batch[index];
        if (processedPages.has(item.url) || extractedChapterUrls.has(item.url)) continue;
        await processPage(results[index]);
      }
    }
    const shouldReverse = reverseFromRule || enabled(this.tocRule.reverseToc ?? this.tocRule.isReverse);
    if (shouldReverse) chapters.reverse();
    const seenChapters = new Set();
    const uniqueChapters = [];
    for (const chapter of chapters) {
      const key = chapter.chapterUrl || chapter.name;
      if (key) {
        if (seenChapters.has(key)) continue;
        seenChapters.add(key);
      }
      chapter.index = uniqueChapters.length;
      uniqueChapters.push(chapter);
    }
    book.variable = this.kernel.variableValue(invocation.id);
    return { chapters: uniqueChapters, book };
  }

  async content(payload, invocation) {
    const firstUrl = String(payload.chapterUrl ?? payload.chapter?.chapterUrl ?? payload.chapter?.url ?? payload.url ?? '');
    sourceRequire(firstUrl);
    this.kernel.ruleVariables(invocation.id);
    const chapter = { ...(payload.chapter ?? {}) };
    let title = String(chapter.title ?? chapter.name ?? '');
    if (chapter.isVolume && title && firstUrl.startsWith(title)) {
      const content = String(chapter.updateTime ?? chapter.time ?? '');
      return { title, chapter: { ...chapter, variable: this.kernel.variableValue(invocation.id) },
        chapterUrl: firstUrl, content, blocks: contentBlocks(content, this.limits), imageStyle: '', nextUrls: [] };
    }
    const catalog = payload.catalog ?? payload.book?.catalog ?? payload.book?.chapters;
    const chapterIndex = chapter.index ?? chapter.chapterIndex ?? payload.chapterIndex;
    const nextChapter = Array.isArray(catalog) && Number.isSafeInteger(chapterIndex)
      ? catalog[chapterIndex + 1] : null;
    const nextChapterUrl = resolveLegadoUrl(payload.nextChapterUrl ?? nextChapter?.chapterUrl ?? nextChapter?.url ?? '',
      payload.bookUrl ?? firstUrl);
    payload = { ...payload, chapter, nextChapterUrl };
    const queue = [{ template: firstUrl, baseUrl: payload.bookUrl ?? this.source.bookSourceUrl }];
    const pages = [];
    const requestedPages = new Set();
    const processedPages = new Set();
    const visited = [];
    let responseUrl = firstUrl;
    while (queue.length) {
      if (invocation.signal.aborted) throw sourceSafeError(invocation.signal.reason, 'CANCELLED');
      const { template, baseUrl } = queue.shift();
      const url = resolveLegadoUrl(template, baseUrl);
      if (processedPages.has(url) ||
          visited.length > 0 && url === nextChapterUrl) continue;
      const response = await this.request(template, payload, invocation, { baseUrl,
        ...(visited.length === 0 ? { webJs: this.contentRule.webJs,
          sourceRegex: this.contentRule.sourceRegex } : {}) }, requestedPages);
      if (!response) continue;
      if (visited.length && response.url === nextChapterUrl) continue;
      if (response.bodylessGet) {
        if (processedPages.has(response.url)) continue;
        processedPages.add(response.url);
      }
      if (!visited.length) responseUrl = response.url;
      visited.push(response.url);
      const content = await this.initialized(this.contentRule, response.data, payload, invocation, {
        baseUrl: response.url,
      });
      const pageTitle = await this.string(this.contentRule.title, content, payload, invocation, { baseUrl: response.url });
      if (pageTitle) title = pageTitle;
      const value = await this.string(this.contentRule.content, content, payload, invocation, {
        baseUrl: response.url,
      }, { html: true });
      if (value) pages.push(resolveContentImages(value, { ...this.limits, baseUrl: response.url }));
      if (this.contentRule.nextContentUrl) {
        const next = await this.values(this.contentRule.nextContentUrl, content, payload, invocation,
          { baseUrl: response.url });
        for (const item of next.flatMap(value => typeof value === 'string' ? value.split(/\r?\n/) : [value])) {
          const template = text(item);
          const nextUrl = resolveLegadoUrl(template, response.url);
          if (nextUrl && nextUrl !== nextChapterUrl &&
              !processedPages.has(nextUrl)) {
            queue.push({ template, baseUrl: response.url });
          }
        }
      }
    }
    let content = pages.join('\n');
    if (this.contentRule.replaceRegex) content = await this.string(this.contentRule.replaceRegex, content,
      payload, invocation, { baseUrl: responseUrl }, { html: true });
    const blocks = contentBlocks(content, { ...this.limits, baseUrl: responseUrl });
    Object.assign(chapter, { title, name: title, chapterUrl: responseUrl, url: responseUrl,
      variable: this.kernel.variableValue(invocation.id) });
    return {
      title, chapter, chapterUrl: responseUrl, content, blocks, nextUrls: visited,
      type: Number(this.source.bookSourceType ?? 0) || 0,
      imageStyle: String(this.contentRule.imageStyle ?? ''),
    };
  }

  async loginStatus(payload, invocation) {
    const url = String(payload.url ?? this.source.loginUrl ?? this.source.bookSourceUrl ?? '');
    if (this.source.loginCheckJs) {
      const response = await this.request(url, payload, invocation, { baseUrl: url });
      const value = await this.evaluate(this.source.loginCheckJs, payload, invocation, {
        result: response.data, baseUrl: response.url,
      });
      const loggedIn = typeof value === 'string'
        ? !['', '0', 'false', 'null', 'undefined'].includes(value.trim().toLowerCase())
        : Boolean(value);
      return { loggedIn, value };
    }
    const cookie = url
      ? await this.kernel.capability(
        'legado.cookieGet',
        { url },
        this.kernel.invocationContext(invocation),
      )
      : '';
    return { loggedIn: Boolean(cookie), cookiePresent: Boolean(cookie) };
  }

  async login(payload, invocation) {
    const url = String(payload.url ?? this.source.loginUrl ?? this.source.bookSourceUrl ?? '');
    sourceRequire(url, 'WEB_INTERACTION_REQUIRED');
    return {
      value: await this.kernel.capability('legado.web', {
        mode: 'login', url, title: String(this.source.bookSourceName ?? ''),
      }, this.kernel.invocationContext(invocation)),
    };
  }

  async image(payload, invocation) {
    let body = payload.body, url = payload.url ?? '';
    const data = /^data:image\/[A-Za-z0-9.+-]+;base64,([\s\S]*)$/.exec(url);
    if (body === undefined && data) body = base64ToBytes(data[1]);
    if (body === undefined && url) {
      const response = await this.request(url, payload, invocation, { baseUrl: payload.bookUrl ?? url });
      sourceRequire(response.statusCode >= 200 && response.statusCode < 300, 'HTTP_ERROR');
      body = response.body; url = response.url;
    }
    const script = payload.kind === 'cover' ? this.source.coverDecodeJs ??
      this.source.imageDecode ?? this.source.imageDecrypt
      : this.contentRule.imageDecode ?? this.contentRule.imageDecrypt ??
        this.source.imageDecode ?? this.source.imageDecrypt ?? this.source.coverDecodeJs;
    body ??= '';
    if (!script) return { body, url };
    let value = await this.evaluate(script, payload, invocation, {
      result: body, baseUrl: url,
    });
    if (payload.kind && typeof value === 'string' && /^https?:\/\//i.test(value)) {
      const response = await this.request(value, payload, invocation, { baseUrl: url });
      sourceRequire(response.statusCode >= 200 && response.statusCode < 300, 'HTTP_ERROR');
      value = response.body; url = response.url;
    }
    return { body: value, url };
  }

  async payAction(payload, invocation) {
    sourceRequire(this.contentRule.payAction, 'UNSUPPORTED_ACTION');
    sourceRequire(payload.bookUrl && (payload.chapterUrl || payload.chapter?.chapterUrl || payload.chapter?.url));
    this.kernel.ruleVariables(invocation.id);
    const baseUrl = payload.chapterUrl ?? payload.chapter?.chapterUrl ?? payload.chapter?.url;
    const action = String(this.contentRule.payAction).trim();
    let value = /^(?:https?:\/\/|\/|\.)/i.test(action)
      ? absolute(await this.render(action, payload, invocation, { baseUrl }), baseUrl)
      : await this.evaluate(action, payload, invocation, { baseUrl });
    let type = enabled(value) ? 'success' : 'result';
    let url;
    if (typeof value === 'string' && /^https?:\/\//i.test(value.trim())) {
      url = value.trim(); type = 'url';
      value = await this.kernel.capability('legado.web', {
        mode: 'browser', url, headers: await this.headers(payload, invocation),
        title: String(payload.chapter?.title ?? payload.chapter?.name ?? ''),
      }, this.kernel.invocationContext(invocation));
    }
    return { type, ...(url ? { url } : {}), value: value ?? null, chapter: { ...payload.chapter,
      variable: this.kernel.variableValue(invocation.id) } };
  }

  invoke(action, payload, invocation) {
    const method = this[action];
    if (typeof method !== 'function') throw sourceFault('UNSUPPORTED_ACTION');
    sourceObject(payload);
    return method.call(this, payload, invocation);
  }
}
