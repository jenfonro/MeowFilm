import { domHTML, domText, parseMarkup } from './dom.js';
import {
  parseMaybeJSON as parseValue, resolveAbsoluteUrl as absolute,
  sourceFault, sourceObject, sourceRequire, sourceSafeError,
} from './errors.js';
import { normalizeBook } from './rules.js';
import { contentBlocks } from './content.js';
import { base64ToBytes } from './capabilities.js';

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
const guestEntries = Object.freeze([
  'search', 'info', 'chapter', 'content', 'getfinds', 'find',
  'login', 'getloginurl', 'imagedecrypt', 'shouldOverrideUrlLoading',
  'pay', 'gethelp',
]);
const retryableDefinitionFailures = new Set([
  'NETWORK_ERROR',
  'HTTP_ERROR',
  'INVALID_RESPONSE',
]);

function remoteHtmlCandidates(value) {
  const entries = String(value ?? '').trim().split(/\s+/).filter(Boolean);
  sourceRequire(entries.length > 0, 'SCRIPT_PROTOCOL_ERROR');
  return entries.map(entry => {
    let url;
    try { url = new URL(entry); }
    catch { throw sourceFault('SCRIPT_PROTOCOL_ERROR'); }
    sourceRequire(['http:', 'https:'].includes(url.protocol), 'SCRIPT_PROTOCOL_ERROR');
    return url.href;
  });
}

function listValue(value, keys = []) {
  const parsed = parseValue(value);
  if (Array.isArray(parsed)) return parsed;
  if (parsed && typeof parsed === 'object') {
    for (const key of keys) if (Array.isArray(parsed[key])) return parsed[key];
  }
  throw sourceFault('SCRIPT_PROTOCOL_ERROR');
}

function validItems(items) {
  const valid = items.map(parseValue).filter(item => item && typeof item === 'object' && !Array.isArray(item));
  sourceRequire(items.length === 0 || valid.length > 0, 'SCRIPT_PROTOCOL_ERROR');
  return valid;
}

function bookValue(value, source, baseUrl) {
  const parsed = parseValue(value);
  sourceRequire(parsed && typeof parsed === 'object' && !Array.isArray(parsed), 'SCRIPT_PROTOCOL_ERROR');
  const input = parsed;
  const book = normalizeBook({
    ...input,
    bookUrl: input.bookUrl ?? input.url,
    tocUrl: input.tocUrl ?? input.bookUrl ?? input.url,
    latestChapterTitle: input.latestChapterTitle ?? input.lastChapter,
  }, source);
  book.bookUrl = absolute(book.bookUrl, baseUrl);
  book.tocUrl = absolute(book.tocUrl, baseUrl);
  book.coverUrl = absolute(book.coverUrl, baseUrl);
  return book;
}

function chapterValue(value, index, baseUrl) {
  const parsed = parseValue(value);
  sourceRequire(parsed && typeof parsed === 'object' && !Array.isArray(parsed), 'SCRIPT_PROTOCOL_ERROR');
  const input = parsed;
  const name = input.name ?? input.title ?? '', url = input.chapterUrl ?? input.chapterId ?? input.url ?? '';
  const title = input.title ?? name;
  sourceRequire(typeof name === 'string' && typeof title === 'string' &&
    typeof url === 'string' && (name || url), 'SCRIPT_PROTOCOL_ERROR');
  return {
    name,
    chapterUrl: absolute(url, baseUrl),
    index,
    isPay: Boolean(input.isPay),
    isVip: Boolean(input.isVip),
    isVolume: Boolean(input.isVolume),
    tag: String(input.tag ?? ''),
    title,
    url: absolute(url, baseUrl),
    updateTime: String(input.updateTime ?? input.time ?? ''),
    variable: input.variable ?? null,
  };
}

function sourceProgram(html) {
  const document = parseMarkup(html);
  const scripts = [...document.querySelectorAll('script')];
  const records = scripts.map(script => ({
    source: script.getAttribute('src') ?? '',
    type: script.getAttribute('type') ?? '',
    code: domText(script, true) || String(script.textContent ?? ''),
  }));
  for (const script of scripts) script.remove();
  return { records, document: domHTML(document, true) };
}

const bundledCryptoJs = new Set([
  'AES', 'DES', 'MD5', 'SHA1', 'SHA256', 'SHA512',
  'HmacMD5', 'HmacSHA1', 'HmacSHA256', 'HmacSHA512',
  'enc', 'lib', 'mode', 'pad',
]);

function requiresExternalCryptoJs(records) {
  for (const record of records) {
    if (record.source) continue;
    for (const match of record.code.matchAll(/\bCryptoJS\.([A-Za-z_$][\w$]*)/g)) {
      if (!bundledCryptoJs.has(match[1])) return true;
    }
  }
  return false;
}

function bundledExternal(value, externalCryptoJs) {
  const source = String(value).replaceAll('&amp;', '&');
  if (/crypto-js(?:\.min)?\.js(?:$|[?#])/i.test(source)) return !externalCryptoJs;
  return /(?:jquery(?:-\d+(?:\.\d+)*)?|domino|(?:js-)?sha1)(?:\.min)?\.js(?:$|[?#])/i
    .test(source);
}

function ignoredExternal(value) {
  const source = String(value).replaceAll('&amp;', '&');
  return /^(?:https?:)?\/\/local\.adguard\.org(?:[/?#]|$)/i.test(source) ||
    /^(?:https?:)?\/\/static\.cloudflareinsights\.com\/beacon(?:\.min)?\.js(?:[/?#]|$)/i
      .test(source) ||
    /(?:^|\/)bt-stats\.js\?(?=[^#]*\bsite=)/i.test(source);
}

function executableProgram(records) {
  const externalCryptoJs = requiresExternalCryptoJs(records);
  return records.some(record => {
    if (record.type && !/^(?:text\/javascript|application\/javascript|module)$/i.test(record.type)) {
      return false;
    }
    if (record.code.trim()) return true;
    return Boolean(record.source) &&
      !ignoredExternal(record.source) &&
      !bundledExternal(record.source, externalCryptoJs);
  });
}

export class QysgAdapter {
  constructor({ source, kernel, limits }) {
    Object.assign(this, { source, kernel, limits });
    this.actions = Object.freeze([]);
    this.available = new Set();
  }

  async startupRequest(input) {
    try {
      return await this.kernel.startupText(input);
    } catch (error) {
      const failure = sourceSafeError(error, 'NETWORK_ERROR');
      if (failure.code === 'TIMEOUT' && !this.kernel.signal.aborted) {
        throw sourceFault('NETWORK_ERROR');
      }
      throw failure;
    }
  }

  async prepareProgram(program, baseUrl, emptyCode = 'SCRIPT_PROTOCOL_ERROR') {
    const records = program.records;
    const externalCryptoJs = requiresExternalCryptoJs(records);
    const plan = [];
    for (const record of records) {
      if (record.source && ignoredExternal(record.source)) continue;
      if (record.type && !/^(?:text\/javascript|application\/javascript|module)$/i.test(record.type)) continue;
      if (record.type.toLowerCase() === 'module') throw sourceFault('UNSUPPORTED_DEPENDENCY');
      if (record.source) {
        if (bundledExternal(record.source, externalCryptoJs)) continue;
        plan.push({
          kind: 'external',
          source: record.source,
          isCryptoJs: /crypto-js(?:\.min)?\.js(?:$|[?#])/i.test(record.source),
        });
      } else if (record.code.trim()) {
        plan.push({ kind: 'inline', code: record.code });
      }
    }
    const pending = new Map();
    const externalEntries = plan.filter(entry => entry.kind === 'external');
    const fetched = await Promise.all(externalEntries.map(entry => {
      const key = absolute(entry.source, baseUrl);
      let work = pending.get(key);
      if (!work) {
        work = this.startupRequest({
          kind: 'qysg.script',
          url: entry.source,
          baseUrl,
        });
        pending.set(key, work);
      }
      return work;
    }));
    const chunks = [];
    const append = value => {
      const code = String(value);
      if (!code.trim()) return;
      chunks.push(code);
    };
    let fetchIndex = 0;
    for (const entry of plan) {
      if (entry.kind === 'inline') {
        append(entry.code);
      } else {
        const response = fetched[fetchIndex++];
        append(response.data);
        if (entry.isCryptoJs) {
          append(`if (module && module.exports && module.exports.DES) {
            globalThis.CryptoJS = module.exports;
          }`);
        }
      }
    }
    sourceRequire(chunks.length > 0, emptyCode);
    return chunks.join('\n;\n');
  }

  async sourceDefinition() {
    const configured = String(this.source.html ?? '');
    sourceRequire(configured.length > 0);
    if (/<script\b/i.test(configured)) {
      const program = sourceProgram(configured);
      const baseUrl = String(this.source.bookSourceUrl ?? '').trim();
      return { document: program.document, baseUrl, code: await this.prepareProgram(program, baseUrl) };
    }

    return this.kernel.startupResource('qysg.definition', '', async () => {
      let failure = sourceFault('INVALID_RESPONSE');
      for (const url of remoteHtmlCandidates(configured)) {
        try {
          const response = await this.startupRequest({ url });
          sourceRequire(typeof response.data === 'string' && /<script\b/i.test(response.data), 'INVALID_RESPONSE');
          const program = sourceProgram(response.data);
          sourceRequire(executableProgram(program.records), 'INVALID_RESPONSE');
          const code = await this.prepareProgram(program, response.url, 'INVALID_RESPONSE');
          return { document: program.document, baseUrl: response.url, code };
        } catch (error) {
          failure = sourceSafeError(error, 'NETWORK_ERROR');
          if (!retryableDefinitionFailures.has(failure.code)) throw failure;
        }
      }
      throw failure;
    });
  }

  async start() {
    sourceRequire(typeof this.source.html === 'string' && this.source.html.length > 0);
    // Admission knows the protocol actions; guest support is discovered on first use.
    this.actions = standardActions;
  }

  ensureSandbox() {
    return this.sandboxPromise ??= (async () => {
      const definition = await this.sourceDefinition();
      this.baseUrl = definition.baseUrl;
      this.kernel.setInitialDocument(definition.document);
      const descriptor = await this.kernel.loadSandbox('qysg', definition.code, {
        entries: guestEntries,
        actions: guestEntries,
        baseUrl: definition.baseUrl,
      });
      for (const action of descriptor.actions ?? []) this.available.add(action);
      const supported = {
        search: this.available.has('search'),
        exploreKinds: this.available.has('getfinds'),
        explore: this.available.has('find'),
        bookInfo: this.available.has('info'),
        toc: this.available.has('chapter'),
        content: this.available.has('content'),
        loginStatus: true,
        login: Boolean(this.source.login || this.available.has('login') ||
          String(this.source.bookSourceUrl ?? '').trim()),
        image: true,
        payAction: this.available.has('pay'),
      };
      this.actions = Object.freeze(standardActions.filter(action => supported[action]));
    })();
  }

  async guest(action, payload, invocation) {
    await this.ensureSandbox();
    sourceRequire(this.available.has(action), 'CAPABILITY_UNAVAILABLE');
    return this.kernel.invokeGuest(action, payload, invocation);
  }

  async search(payload, invocation) {
    const value = await this.guest('search', payload, invocation);
    const baseUrl = absolute(payload.baseUrl, this.baseUrl) || this.baseUrl;
    return {
      books: validItems(listValue(value, ['books', 'list']))
        .map(item => bookValue(item, this.source, baseUrl)),
      page: Number(payload.page ?? 1),
    };
  }

  async exploreKinds(_payload, invocation) {
    const value = await this.guest('getfinds', {}, invocation);
    return {
      kinds: validItems(listValue(value, ['kinds', 'list'])).map(input => {
        return {
          title: String(input.title ?? input.name ?? ''),
          url: String(input.url ?? ''),
          type: Number(input.type ?? 0) || 0,
          js: String(input.js ?? ''),
        };
      }),
    };
  }

  async explore(payload, invocation) {
    const value = await this.guest('find', payload, invocation);
    const baseUrl = absolute(payload.url ?? payload.baseUrl, this.baseUrl) || this.baseUrl;
    return {
      books: validItems(listValue(value, ['books', 'list']))
        .map(item => bookValue(item, this.source, baseUrl)),
      page: Number(payload.page ?? 1),
    };
  }

  async bookInfo(payload, invocation) {
    const value = await this.guest('info', payload, invocation);
    const baseUrl = absolute(payload.bookUrl ?? payload.url ?? payload.book?.bookUrl ??
      payload.baseUrl, this.baseUrl) || this.baseUrl;
    return { book: bookValue(value, this.source, baseUrl) };
  }

  async toc(payload, invocation) {
    const value = await this.guest('chapter', payload, invocation);
    const bookUrl = absolute(payload.bookUrl ?? payload.book?.bookUrl, this.baseUrl) || this.baseUrl;
    const baseUrl = absolute(payload.tocUrl ?? payload.book?.tocUrl ?? payload.url ??
      payload.baseUrl, bookUrl) || bookUrl;
    const chapters = listValue(value, ['chapters', 'list'])
      .map((item, index) => chapterValue(item, index, baseUrl));
    return { chapters };
  }

  async content(payload, invocation) {
    const value = parseValue(await this.guest('content', payload, invocation));
    const chapter = { ...(payload.chapter ?? {}) };
    const baseUrl = String(payload.chapterUrl ?? chapter.chapterUrl ?? payload.url ?? '');
    if (value && typeof value === 'object' && !Array.isArray(value)) {
      const content = String(value.content ?? value.data ?? '');
      const title = String(value.title ?? chapter.title ?? chapter.name ?? '');
      return { ...value, title, chapter: { ...chapter, ...value.chapter, title, name: title },
        content, blocks: contentBlocks(content, { ...this.limits, baseUrl }),
        imageStyle: String(value.imageStyle ?? '') };
    }
    const content = String(value ?? '');
    return { title: String(chapter.title ?? chapter.name ?? ''), chapter, content,
      blocks: contentBlocks(content, { ...this.limits, baseUrl }), imageStyle: '' };
  }

  async loginStatus(_payload, invocation) {
    let loginUrl = String(this.source.bookSourceUrl ?? '');
    if (this.available.has('getloginurl')) {
      loginUrl = String(await this.guest('getloginurl', {}, invocation) ?? loginUrl);
    }
    return { supported: Boolean(this.source.login || this.available.has('login') || loginUrl.trim()), loginUrl };
  }

  async login(payload, invocation) {
    if (this.available.has('login')) {
      return { value: await this.guest('login', payload, invocation) };
    }
    const status = await this.loginStatus(payload, invocation);
    sourceRequire(status.supported && status.loginUrl, 'WEB_INTERACTION_REQUIRED');
    return {
      value: await this.kernel.qysgBridge('startBrowser', [
        status.loginUrl, String(this.source.bookSourceName ?? ''), '{}',
      ], this.kernel.invocationContext(invocation)),
    };
  }

  async image(payload, invocation) {
    await this.ensureSandbox();
    const data = /^data:image\/[A-Za-z0-9.+-]+;base64,([\s\S]*)$/.exec(String(payload.url ?? ''));
    if (payload.body === undefined && data) payload = { ...payload, body: base64ToBytes(data[1]) };
    if (payload.body === undefined && payload.url) {
      const response = await this.kernel.http.request({
        url: payload.url, baseUrl: payload.bookUrl ?? this.baseUrl,
        headers: this.source.header ?? {},
      }, this.kernel.invocationContext(invocation));
      sourceRequire(response.statusCode >= 200 && response.statusCode < 300, 'HTTP_ERROR');
      payload = { ...payload, body: response.body, url: response.url };
    }
    if (!this.available.has('imagedecrypt')) {
      return { url: String(payload.url ?? ''), body: payload.body ?? '' };
    }
    let body = await this.guest('imagedecrypt', payload, invocation);
    if (payload.kind && typeof body === 'string' && /^https?:\/\//i.test(body)) {
      const response = await this.kernel.http.request({ url: body, baseUrl: payload.url,
        headers: this.source.header ?? {} }, this.kernel.invocationContext(invocation));
      sourceRequire(response.statusCode >= 200 && response.statusCode < 300, 'HTTP_ERROR');
      body = response.body;
    }
    return {
      url: String(payload.url ?? ''),
      body,
    };
  }

  async payAction(payload, invocation) {
    sourceRequire(payload.bookUrl && (payload.chapterUrl || payload.chapter?.chapterUrl || payload.chapter?.url));
    return { value: await this.guest('pay', {
      ...payload, url: payload.chapterUrl ?? payload.chapter?.chapterUrl ?? payload.chapter?.url,
    }, invocation) };
  }

  async invoke(action, payload, invocation) {
    await this.ensureSandbox();
    sourceRequire(this.actions.includes(action), 'UNSUPPORTED_ACTION');
    sourceObject(payload);
    return this[action](payload, invocation);
  }
}
