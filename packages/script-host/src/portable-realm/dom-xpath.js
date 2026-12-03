import { state, taskContext, sync, error, objectEntries, objectCreate, objectAssign, objectKeys, objectFreeze, arrayFrom, arrayMap, isArray, HostProxy, call, documentRootsHas, documentRootsSet, documentRootsGet } from './globals.js';
import { ScriptBuffer, PortableURL, PortableURLSearchParams, CryptoJS, createJava, sha1 } from './encoding-crypto.js';
export class NodeHandle {
    constructor(taskId, nodeId) { this.__taskId = taskId; this.__nodeId = nodeId; }
    get innerHTML() { return sync(this.__taskId, 'dom.html', { nodeId:this.__nodeId }); }
    set innerHTML(value) { sync(this.__taskId, 'dom.setHtml', { nodeId:this.__nodeId, html:String(value) }); }
    get outerHTML() { return sync(this.__taskId, 'dom.html', { nodeId:this.__nodeId, outer:true }); }
    get textContent() { return sync(this.__taskId, 'dom.text', { nodeId:this.__nodeId }); }
    set textContent(value) { sync(this.__taskId, 'dom.setText', { nodeId:this.__nodeId, text:String(value) }); }
    get innerText() { return this.textContent; }
    set innerText(value) { this.textContent = value; }
    get nodeType() { return sync(this.__taskId, 'dom.prop', { nodeId:this.__nodeId, name:'nodeType' }); }
    get nodeValue() { return sync(this.__taskId, 'dom.prop', { nodeId:this.__nodeId, name:'nodeValue' }); }
    set nodeValue(value) {
      sync(this.__taskId, 'dom.prop', { nodeId:this.__nodeId, name:'nodeValue', value });
    }
    get tagName() { return sync(this.__taskId, 'dom.tagName', { nodeId:this.__nodeId }); }
    get nodeName() { return sync(this.__taskId, 'dom.prop', { nodeId:this.__nodeId, name:'nodeName' }); }
    get id() { return this.getAttribute('id') || ''; }
    set id(value) { this.setAttribute('id', value); }
    get className() { return this.getAttribute('class') || ''; }
    set className(value) { this.setAttribute('class', value); }
    get value() { return sync(this.__taskId, 'dom.prop', { nodeId:this.__nodeId, name:'value' }) ?? ''; }
    set value(value) { sync(this.__taskId, 'dom.prop', { nodeId:this.__nodeId, name:'value', value:String(value) }); }
    get href() { return this.getAttribute('href') || ''; }
    set href(value) { this.setAttribute('href', value); }
    get src() { return this.getAttribute('src') || ''; }
    set src(value) { this.setAttribute('src', value); }
    get documentElement() { return this.nodeType === 9 ? this.querySelector('html') : null; }
    get head() { return this.nodeType === 9 ? this.querySelector('head') : null; }
    get body() { return this.nodeType === 9 ? this.querySelector('body') : null; }
    createElement(tag) {
      const value = sync(this.__taskId, 'dom.create', {
        nodeId:this.__nodeId, tag:String(tag),
      });
      return new state.NodeHandle(this.__taskId, value.nodeId);
    }
    createTextNode(text) {
      const value = sync(this.__taskId, 'dom.createText', {
        nodeId:this.__nodeId, text:String(text),
      });
      return new state.NodeHandle(this.__taskId, value.nodeId);
    }
    get title() {
      return this.nodeType === 9 ? this.querySelector('title')?.textContent ?? '' : '';
    }
    set title(value) {
      if (this.nodeType !== 9) return;
      const title = this.querySelector('title');
      if (title) title.textContent = value;
    }
    get children() { return nodeList(this.__taskId, 'dom.children', this.__nodeId); }
    get childNodes() { return nodeList(this.__taskId, 'dom.childNodes', this.__nodeId); }
    get firstChild() { return this.childNodes[0] || null; }
    get lastChild() {
      const children = this.childNodes;
      return children.length ? children[children.length - 1] : null;
    }
    get dataset() {
      const self = this;
      const attribute = property => 'data-' + String(property)
        .replace(/[A-Z]/g, value => '-' + value.toLowerCase());
      return new Proxy(Object.create(null), {
        get(_target, property) {
          if (property === Symbol.toStringTag) return 'DOMStringMap';
          if (property === 'then') return undefined;
          const value = self.getAttribute(attribute(property));
          return value === null ? undefined : value;
        },
        set(_target, property, value) {
          self.setAttribute(attribute(property), value);
          return true;
        },
        deleteProperty(_target, property) {
          self.removeAttribute(attribute(property));
          return true;
        },
      });
    }
    get style() {
      const self = this;
      const propertyName = property => String(property).replace(/[A-Z]/g,
        value => '-' + value.toLowerCase()).toLowerCase();
      const declarations = () => {
        const result = new Map();
        for (const entry of String(self.getAttribute('style') || '').split(';')) {
          const separator = entry.indexOf(':');
          if (separator <= 0) continue;
          result.set(entry.slice(0, separator).trim().toLowerCase(), entry.slice(separator + 1).trim());
        }
        return result;
      };
      const write = values => self.setAttribute('style',
        [...values].map(([name, value]) => name + ': ' + value).join('; '));
      const methods = {
        get cssText() { return self.getAttribute('style') || ''; },
        set cssText(value) { self.setAttribute('style', String(value)); },
        getPropertyValue(name) { return declarations().get(propertyName(name)) || ''; },
        setProperty(name, value) {
          const values = declarations();
          values.set(propertyName(name), String(value));
          write(values);
        },
        removeProperty(name) {
          const values = declarations();
          const key = propertyName(name);
          const previous = values.get(key) || '';
          values.delete(key);
          write(values);
          return previous;
        },
      };
      return new Proxy(methods, {
        get(target, property) {
          if (property in target) {
            const value = target[property];
            return typeof value === 'function' ? value.bind(target) : value;
          }
          if (property === Symbol.toStringTag) return 'CSSStyleDeclaration';
          if (property === 'then') return undefined;
          return declarations().get(propertyName(property)) || '';
        },
        set(target, property, value) {
          if (property === 'cssText') {
            target.cssText = value;
            return true;
          }
          target.setProperty(property, value);
          return true;
        },
      });
    }
    get nextElementSibling() {
      const value = sync(this.__taskId, 'dom.next', { nodeId:this.__nodeId });
      return value ? new state.NodeHandle(this.__taskId, value.nodeId) : null;
    }
    get previousElementSibling() {
      const value = sync(this.__taskId, 'dom.previous', { nodeId:this.__nodeId });
      return value ? new state.NodeHandle(this.__taskId, value.nodeId) : null;
    }
    get parentNode() {
      const value = sync(this.__taskId, 'dom.parent', { nodeId:this.__nodeId });
      return value ? new state.NodeHandle(this.__taskId, value.nodeId) : null;
    }
    get parentElement() { return this.parentNode; }
    get classList() {
      const self = this;
      return Object.freeze({
        contains(token) {
          return sync(self.__taskId, 'dom.classList',
            { nodeId:self.__nodeId, operation:'contains', token:String(token) });
        },
        add(...tokens) {
          for (const token of tokens) sync(self.__taskId, 'dom.classList',
            { nodeId:self.__nodeId, operation:'add', token:String(token) });
        },
        remove(...tokens) {
          for (const token of tokens) sync(self.__taskId, 'dom.classList',
            { nodeId:self.__nodeId, operation:'remove', token:String(token) });
        },
        toggle(token, force) {
          return sync(self.__taskId, 'dom.classList',
            { nodeId:self.__nodeId, operation:'toggle', token:String(token), force });
        },
      });
    }
    appendChild(child) {
      if (!(child instanceof state.NodeHandle)) throw error('INVALID_ARGUMENT');
      sync(this.__taskId, 'dom.append', { nodeId:this.__nodeId, childId:child.__nodeId });
      return child;
    }
    append(...children) {
      for (const child of children) {
        if (child instanceof state.NodeHandle) this.appendChild(child);
        else {
          const value = sync(this.__taskId, 'dom.createText',
            { nodeId:this.__nodeId, text:String(child) });
          this.appendChild(new state.NodeHandle(this.__taskId, value.nodeId));
        }
      }
    }
    replaceWith(value) {
      const child = value instanceof state.NodeHandle ? value : (() => {
        const created = sync(this.__taskId, 'dom.createText', {
          nodeId:this.__nodeId, text:String(value),
        });
        return new state.NodeHandle(this.__taskId, created.nodeId);
      })();
      sync(this.__taskId, 'dom.replace', {
        nodeId:this.__nodeId, childId:child.__nodeId,
      });
    }
    cloneNode(deep = false) {
      const value = sync(this.__taskId, 'dom.clone', {
        nodeId:this.__nodeId, deep:Boolean(deep),
      });
      return new state.NodeHandle(this.__taskId, value.nodeId);
    }
    removeChild(child) { child.remove(); return child; }
    remove() { sync(this.__taskId, 'dom.remove', { nodeId:this.__nodeId }); }
    getAttribute(name) { return sync(this.__taskId, 'dom.attr', { nodeId:this.__nodeId, name:String(name) }); }
    hasAttribute(name) {
      return sync(this.__taskId, 'dom.hasAttr', { nodeId:this.__nodeId, name:String(name) });
    }
    setAttribute(name, value) {
      sync(this.__taskId, 'dom.setAttr',
        { nodeId:this.__nodeId, name:String(name), value:String(value) });
    }
    removeAttribute(name) {
      sync(this.__taskId, 'dom.removeAttr', { nodeId:this.__nodeId, name:String(name) });
    }
    matches(selector) {
      return sync(this.__taskId, 'dom.matches', { nodeId:this.__nodeId, selector:String(selector) });
    }
    closest(selector) {
      const value = sync(this.__taskId, 'dom.closest',
        { nodeId:this.__nodeId, selector:String(selector) });
      return value ? new state.NodeHandle(this.__taskId, value.nodeId) : null;
    }
    querySelectorAll(selector) {
      if (![1, 9, 11].includes(this.nodeType)) return [];
      return queryNodes(this.__taskId, this.__nodeId, selector);
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] || null; }
    getElementById(id) { return this.querySelector('[id=' + JSON.stringify(String(id)) + ']'); }
    getElementsByTagName(name) { return this.querySelectorAll(String(name)); }
    getElementsByClassName(name) {
      return this.querySelectorAll(String(name).trim().split(/\s+/).filter(Boolean)
        .map(value => '.' + value.replace(/[^\w-]/g, character =>
          '\\' + character.codePointAt(0).toString(16) + ' ')).join(''));
    }
    getElementsByName(name) {
      return this.querySelectorAll('[name=' + JSON.stringify(String(name)) + ']');
    }
    contains(child) {
      return child instanceof state.NodeHandle && sync(this.__taskId, 'dom.contains',
        { nodeId:this.__nodeId, childId:child.__nodeId });
    }
    isSameNode(other) {
      return other instanceof state.NodeHandle &&
        other.__taskId === this.__taskId && other.__nodeId === this.__nodeId;
    }
    addEventListener() {}
    removeEventListener() {}
    dispatchEvent() { return true; }
    click() {}
    text() { return this.textContent; }
    html() { return this.innerHTML; }
    attr(name, value) {
      if (value === undefined) return this.getAttribute(name);
      this.setAttribute(name, value);
      return this;
    }
    select(selector) { return elementList(this.querySelectorAll(selector)); }
    selectFirst(selector) { return this.querySelector(selector); }
    toString() { return this.outerHTML; }
  }
export const materialize = (taskId, value) => value && value.kind === 'node'
    ? new state.NodeHandle(taskId, value.nodeId) : value?.value ?? '';
export const queryNodes = (taskId, nodeId, selector) =>
    sync(taskId, 'dom.query', { nodeId, selector:String(selector) }).map(value => materialize(taskId, value));
export const elementList = values => {
    values.size = () => values.length;
    values.get = index => values[index < 0 ? values.length + index : index];
    values.first = () => values[0] || null;
    values.toArray = () => values.slice();
    return values;
  };
export const nodeList = (taskId, operation, nodeId) => elementList(
    sync(taskId, operation, { nodeId }).map(value => materialize(taskId, value)),
  );
export class MiniQuery {
    constructor(taskId, values = [], previous = null) {
      this.taskId = taskId;
      this.previous = previous;
      const flatten = value => value instanceof state.MiniQuery ? value.values
        : Array.isArray(value) ? value.flatMap(flatten)
          : value === null || value === undefined ? [] : [value];
      this.values = flatten(values);
      for (let index = 0; index < this.values.length; index++) this[index] = this.values[index];
    }
    get length() { return this.values.length; }
    get innerHTML() { return this.values[0] instanceof state.NodeHandle ? this.values[0].innerHTML : ''; }
    set innerHTML(value) {
      if (this.values[0] instanceof state.NodeHandle) this.values[0].innerHTML = value;
    }
    get textContent() { return this.values.map(value => value?.textContent ?? String(value ?? '')).join(''); }
    get parentNode() { return this.values[0]?.parentNode ?? null; }
    get childNodes() { return this.values[0]?.childNodes ?? []; }
    get classList() { return this.values[0]?.classList; }
    find(selector) {
      const values = this.values.flatMap(value => {
        let own = false;
        if (value instanceof state.NodeHandle) {
          try { own = value.matches(selector); } catch (_) { /* Descendant query may support extensions. */ }
        }
        return [
          ...(own ? [value] : []),
          ...(typeof value?.querySelectorAll === 'function' ? value.querySelectorAll(selector) : []),
        ];
      });
      return new state.MiniQuery(this.taskId, values.filter((value, index) =>
        values.findIndex(other => value === other || value?.isSameNode?.(other)) === index), this);
    }
    querySelectorAll(selector) {
      return this.values.flatMap(value =>
        typeof value?.querySelectorAll === 'function' ? value.querySelectorAll(selector) : []);
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] || null; }
    each(callback) {
      for (let index = 0; index < this.values.length; index++) {
        const value = this.values[index];
        if (callback.call(value, index, value) === false) break;
      }
      return this;
    }
    map(callback) { return this.values.map((value, index) => callback.call(value, index, value)); }
    text(value) {
      if (arguments.length) {
        for (const item of this.values) if (item && 'textContent' in item) item.textContent =
          typeof value === 'function' ? value.call(item, this.values.indexOf(item), item.textContent) : value;
        return this;
      }
      return this.values.map(item => item?.textContent ?? String(item ?? '')).join('');
    }
    html(value) {
      if (arguments.length) {
        for (const item of this.values) if (item instanceof state.NodeHandle) item.innerHTML =
          typeof value === 'function' ? value.call(item, this.values.indexOf(item), item.innerHTML) : value;
        return this;
      }
      return this.values[0] instanceof state.NodeHandle ? this.values[0].innerHTML : '';
    }
    attr(name, value) {
      if (name && typeof name === 'object') {
        for (const [key, child] of Object.entries(name)) this.attr(key, child);
        return this;
      }
      if (arguments.length > 1) {
        for (const item of this.values) if (item instanceof state.NodeHandle) item.setAttribute(name,
          typeof value === 'function' ? value.call(item, this.values.indexOf(item),
            item.getAttribute(name) ?? undefined) : value);
        return this;
      }
      if (!(this.values[0] instanceof state.NodeHandle)) return undefined;
      return this.values[0].getAttribute(name) ?? undefined;
    }
    removeAttr(name) {
      for (const item of this.values) if (item instanceof state.NodeHandle) item.removeAttribute(name);
      return this;
    }
    first() { return new state.MiniQuery(this.taskId, this.values.slice(0, 1), this); }
    last() { return this.eq(-1); }
    eq(index) {
      const offset = index < 0 ? this.values.length + index : index;
      return new state.MiniQuery(this.taskId,
        offset >= 0 ? this.values.slice(offset, offset + 1) : [], this);
    }
    get(index) {
      if (index === undefined) return this.values.slice();
      return this.values[index < 0 ? this.values.length + index : index];
    }
    toArray() { return this.values.slice(); }
    remove() { for (const value of this.values) value.remove?.(); return this; }
    filter(selector) {
      const values = typeof selector === 'function'
        ? this.values.filter((value, index) => selector.call(value, index, value))
        : selector instanceof state.NodeHandle
          ? this.values.filter(value => value === selector || value?.isSameNode?.(selector))
          : selector instanceof state.MiniQuery
            ? this.values.filter(value => selector.values.some(other =>
              value === other || value?.isSameNode?.(other)))
            : this.values.filter(value => value instanceof state.NodeHandle && value.matches(String(selector)));
      return new state.MiniQuery(this.taskId, values, this);
    }
    not(selector) {
      const excluded = this.filter(selector).values;
      return new state.MiniQuery(this.taskId, this.values.filter(value =>
        !excluded.some(other => value === other || value?.isSameNode?.(other))), this);
    }
    slice(start, end) { return new state.MiniQuery(this.taskId, this.values.slice(start, end), this); }
    parent(selector) {
      const values = this.values.map(value => value?.parentElement).filter(Boolean);
      const unique = values.filter((value, index) =>
        values.findIndex(other => value.isSameNode?.(other)) === index);
      const result = new state.MiniQuery(this.taskId, unique, this);
      if (selector === undefined) return result;
      const filtered = result.filter(selector);
      filtered.previous = this;
      return filtered;
    }
    children(selector) {
      const result = new state.MiniQuery(this.taskId,
        this.values.flatMap(value => value instanceof state.NodeHandle ? value.children : []), this);
      if (selector === undefined) return result;
      const filtered = result.filter(selector);
      filtered.previous = this;
      return filtered;
    }
    contents() {
      return new state.MiniQuery(this.taskId,
        this.values.flatMap(value => value instanceof state.NodeHandle ? value.childNodes : []), this);
    }
    next(selector) {
      const result = new state.MiniQuery(this.taskId,
        this.values.map(value => value?.nextElementSibling).filter(Boolean), this);
      if (selector === undefined) return result;
      const filtered = result.filter(selector);
      filtered.previous = this;
      return filtered;
    }
    nextAll(selector) {
      const values = [];
      for (const item of this.values) {
        let value = item?.nextElementSibling;
        while (value) {
          if (!values.some(other => other.isSameNode?.(value))) values.push(value);
          value = value.nextElementSibling;
        }
      }
      const result = new state.MiniQuery(this.taskId, values, this);
      if (selector === undefined) return result;
      const filtered = result.filter(selector);
      filtered.previous = this;
      return filtered;
    }
    prev(selector) {
      const result = new state.MiniQuery(this.taskId,
        this.values.map(value => value?.previousElementSibling).filter(Boolean), this);
      if (selector === undefined) return result;
      const filtered = result.filter(selector);
      filtered.previous = this;
      return filtered;
    }
    closest(selector) {
      const values = this.values.map(value => value?.closest?.(selector)).filter(Boolean);
      return new state.MiniQuery(this.taskId, values.filter((value, index) =>
        values.findIndex(other => value.isSameNode?.(other)) === index), this);
    }
    has(selector) {
      return new state.MiniQuery(this.taskId, this.values.filter(value =>
        value instanceof state.NodeHandle && value.querySelector(selector)), this);
    }
    clone() {
      return new state.MiniQuery(this.taskId,
        this.values.map(value => value instanceof state.NodeHandle ? value.cloneNode(true) : value), this);
    }
    end() { return this.previous || new state.MiniQuery(this.taskId); }
    is(selector) { return this.filter(selector).length > 0; }
    prop(name, value) {
      const first = this.values[0];
      if (arguments.length === 1) {
        return first instanceof state.NodeHandle
          ? sync(first.__taskId, 'dom.prop', { nodeId:first.__nodeId, name:String(name) })
          : undefined;
      }
      for (const item of this.values) if (item instanceof state.NodeHandle) {
        const next = typeof value === 'function'
          ? value.call(item, this.values.indexOf(item),
            sync(item.__taskId, 'dom.prop', { nodeId:item.__nodeId, name:String(name) }))
          : value;
        sync(item.__taskId, 'dom.prop', { nodeId:item.__nodeId, name:String(name), value:next });
      }
      return this;
    }
    hasClass(name) {
      return this.values.some(value => value instanceof state.NodeHandle && value.classList.contains(String(name)));
    }
    addClass(value) {
      const names = String(value).split(/\s+/).filter(Boolean);
      for (const item of this.values) item.classList?.add(...names);
      return this;
    }
    removeClass(value) {
      const names = value === undefined ? null : String(value).split(/\s+/).filter(Boolean);
      for (const item of this.values) {
        if (!(item instanceof state.NodeHandle)) continue;
        if (names) item.classList.remove(...names);
        else item.removeAttribute('class');
      }
      return this;
    }
    toggleClass(name, force) {
      for (const item of this.values) if (item instanceof state.NodeHandle) {
        if (arguments.length > 1) item.classList.toggle(String(name), Boolean(force));
        else item.classList.toggle(String(name));
      }
      return this;
    }
    val(value) {
      if (!arguments.length) return this.values[0] instanceof state.NodeHandle ? this.values[0].value : undefined;
      for (const item of this.values) if (item instanceof state.NodeHandle) item.value =
        typeof value === 'function' ? value.call(item, this.values.indexOf(item), item.value) : value;
      return this;
    }
    empty() {
      for (const item of this.values) if (item instanceof state.NodeHandle) item.innerHTML = '';
      return this;
    }
    append(...values) {
      for (const item of this.values) if (item instanceof state.NodeHandle) {
        for (const value of values.flatMap(child =>
          child instanceof state.MiniQuery ? child.values : Array.isArray(child) ? child : [child])) item.append(value);
      }
      return this;
    }
    ready(callback) {
      if (typeof callback === 'function') callback.call(this.values[0] ?? globalThis.document);
      return this;
    }
    [Symbol.iterator]() { return this.values[Symbol.iterator](); }
  }
export function createDomScope() {
    const currentTask = () => taskContext();
    const parseNodes = (owner, html) => {
      const parsed = sync(owner, 'dom.parse', { html:String(html ?? '') });
      const root = new state.NodeHandle(owner, parsed.rootId);
      const body = root.querySelector('body');
      const values = body?.childNodes?.length ? body.childNodes : root.childNodes;
      return values?.length ? Array.from(values) : [root];
    };
    const ensureDocument = () => {
      const owner = currentTask();
      if (!documentRootsHas(owner)) {
        documentRootsSet(owner, state.protocol === 'qysg'
          ? sync(owner, 'qysg.document', {})
          : sync(owner, 'dom.parse', { html:'<!doctype html><html><body></body></html>' }));
      }
      return { owner, root:documentRootsGet(owner) };
    };
    const document = {
      createElement(tag) {
        const { owner, root } = ensureDocument();
        const value = sync(owner, 'dom.create', { nodeId:root.rootId, tag:String(tag) });
        return new state.NodeHandle(owner, value.nodeId);
      },
      createTextNode(text) {
        const { owner, root } = ensureDocument();
        const value = sync(owner, 'dom.createText', { nodeId:root.rootId, text:String(text) });
        return new state.NodeHandle(owner, value.nodeId);
      },
      querySelectorAll(selector) {
        const { owner, root } = ensureDocument();
        return queryNodes(owner, root.rootId, selector);
      },
      querySelector(selector) { return this.querySelectorAll(selector)[0] || null; },
      getElementById(id) { return this.querySelector('[id=' + JSON.stringify(String(id)) + ']'); },
      getElementsByTagName(name) { return this.querySelectorAll(String(name)); },
      getElementsByClassName(name) {
        return this.querySelectorAll(String(name).trim().split(/\s+/).filter(Boolean)
          .map(value => '.' + value.replace(/[^\w-]/g, character =>
            '\\' + character.codePointAt(0).toString(16) + ' ')).join(''));
      },
      getElementsByName(name) {
        return this.querySelectorAll('[name=' + JSON.stringify(String(name)) + ']');
      },
      addEventListener() {},
      removeEventListener() {},
      dispatchEvent() { return true; },
      write(...values) {
        const body = this.body ?? this.documentElement;
        if (body) body.innerHTML += values.map(value => String(value ?? '')).join('');
      },
      writeln(...values) { this.write(...values, '\n'); },
      readyState:'complete',
    };
    let documentHidden = false;
    Object.defineProperties(document, {
      documentElement:{ get() { return document.querySelector('html'); } },
      head:{ get() { return document.querySelector('head'); } },
      body:{ get() { return document.querySelector('body'); } },
      title:{
        get() { return document.querySelector('title')?.textContent ?? ''; },
        set(value) {
          let title = document.querySelector('title');
          if (!title) {
            title = document.createElement('title');
            (document.head ?? document.documentElement)?.appendChild(title);
          }
          if (title) title.textContent = String(value ?? '');
        },
      },
      textContent:{
        get() {
          const { owner, root } = ensureDocument();
          return new state.NodeHandle(owner, root.rootId).textContent;
        },
        set(value) {
          const target = document.body ?? document.documentElement;
          if (target) target.textContent = String(value ?? '');
        },
      },
      innerText:{
        get() { return document.textContent; },
        set(value) { document.textContent = value; },
      },
      hidden:{
        get() { return documentHidden; },
        set(value) { documentHidden = Boolean(value); },
      },
    });
    document.implementation = {
      createHTMLDocument() {
        const owner = currentTask();
        const parsed = sync(owner, 'dom.parse', { html:'<!doctype html><html><head></head><body></body></html>' });
        return new state.NodeHandle(owner, parsed.rootId);
      },
    };
    const dollar = input => {
      if (input instanceof state.MiniQuery) return input;
      if (input instanceof state.NodeHandle) return new state.MiniQuery(input.__taskId, [input]);
      if (input === document) return new state.MiniQuery(currentTask(), [document]);
      if (typeof input === 'function') { input(); return new state.MiniQuery(currentTask(), [document]); }
      if (Array.isArray(input) || input && typeof input !== 'string' && input[Symbol.iterator]) {
        const values = Array.from(input);
        const owner = values.find(value => value instanceof state.NodeHandle)?.__taskId ?? currentTask();
        return new state.MiniQuery(owner, values);
      }
      if (typeof input === 'string' && input.trim().startsWith('<')) {
        const owner = currentTask();
        return new state.MiniQuery(owner, parseNodes(owner, input));
      }
      if (typeof input === 'string') {
        const owner = currentTask();
        return new state.MiniQuery(owner, document.querySelectorAll(input));
      }
      return new state.MiniQuery(currentTask(), []);
    };
    dollar.parseHTML = value => parseNodes(currentTask(), value);
    dollar.trim = value => String(value ?? '').trim();
    dollar.each = (value, callback) => {
      if (Array.isArray(value) || value?.[Symbol.iterator]) {
        let index = 0;
        for (const child of value) {
          if (callback.call(child, index++, child) === false) break;
        }
      } else if (value && typeof value === 'object') {
        for (const [key, child] of Object.entries(value)) {
          if (callback.call(child, key, child) === false) break;
        }
      }
      return value;
    };
    class DOMParser {
      parseFromString(value) {
        const owner = currentTask();
        const parsed = sync(owner, 'dom.parse', { html:String(value ?? '') });
        return new state.NodeHandle(owner, parsed.rootId);
      }
    }
    return { document, dollar, NodeHandle, MiniQuery, DOMParser };
  }
export class JsoupSelection {
    constructor(taskId, values = [], baseUrl = '', exposeIndexes = true) {
      this.__taskId = taskId;
      this.__baseUrl = values instanceof state.JsoupSelection
        ? values.__baseUrl : String(baseUrl ?? '');
      this.__values = values instanceof state.JsoupSelection ? values.__values.slice()
        : (Array.isArray(values) ? values : [values]).filter(value => value !== null && value !== undefined);
      if (exposeIndexes) {
        for (let index = 0; index < this.__values.length; index++) this[index] = this.__one(index);
      }
    }
    __one(index) {
      const value = this.__values[index < 0 ? this.__values.length + index : index];
      return value instanceof state.NodeHandle
        ? new state.JsoupSelection(this.__taskId, [value], this.__baseUrl, false) : value ?? null;
    }
    get length() { return this.__values.length; }
    size() { return this.__values.length; }
    isEmpty() { return this.__values.length === 0; }
    get(index) { return this.__one(index); }
    first() { return this.__one(0); }
    last() { return this.__one(-1); }
    select(selector) {
      return new state.JsoupSelection(this.__taskId, this.__values.flatMap(value =>
        value instanceof state.NodeHandle ? value.querySelectorAll(selector) : []), this.__baseUrl);
    }
    selectFirst(selector) { return this.select(selector).first(); }
    text() {
      return this.__values.map(value =>
        value instanceof state.NodeHandle ? value.textContent : String(value ?? '')).join(' ').trim();
    }
    ownText() {
      return this.__values.map(value => value instanceof state.NodeHandle
        ? sync(value.__taskId, 'dom.text', { nodeId:value.__nodeId, direct:true })
        : String(value ?? '')).join(' ').trim();
    }
    html() { return this.__values[0] instanceof state.NodeHandle ? this.__values[0].innerHTML : ''; }
    outerHtml() {
      return this.__values.map(value =>
        value instanceof state.NodeHandle ? value.outerHTML : String(value ?? '')).join('');
    }
    attr(name, value) {
      if (arguments.length > 1) {
        for (const item of this.__values) item instanceof state.NodeHandle && item.setAttribute(name, value);
        return this;
      }
      const item = this.__values[0];
      if (!(item instanceof state.NodeHandle)) return '';
      const key = String(name);
      if (key.toLowerCase().startsWith('abs:')) {
        const raw = item.getAttribute(key.slice(4)) ?? '';
        if (!raw) return '';
        try { return new PortableURL(raw, this.__baseUrl || undefined).href; }
        catch (_) { return raw; }
      }
      return item.getAttribute(key) ?? '';
    }
    hasAttr(name) {
      return this.__values[0] instanceof state.NodeHandle && this.__values[0].hasAttribute(name);
    }
    id() { return this.attr('id'); }
    className() { return this.attr('class'); }
    hasClass(name) {
      return this.__values[0] instanceof state.NodeHandle &&
        this.__values[0].classList.contains(String(name));
    }
    tagName() {
      return this.__values[0] instanceof state.NodeHandle
        ? String(this.__values[0].tagName).toLowerCase() : '';
    }
    children() {
      return new state.JsoupSelection(this.__taskId, this.__values.flatMap(value =>
        value instanceof state.NodeHandle ? value.children : []), this.__baseUrl);
    }
    parent() {
      return new state.JsoupSelection(this.__taskId,
        this.__values.map(value => value?.parentElement).filter(Boolean), this.__baseUrl);
    }
    parentNode() { return this.parent(); }
    nextElementSibling() {
      const value = this.__values[0];
      return value instanceof state.NodeHandle && value.nextElementSibling
        ? new state.JsoupSelection(this.__taskId, [value.nextElementSibling], this.__baseUrl) : null;
    }
    previousElementSibling() {
      const value = this.__values[0];
      return value instanceof state.NodeHandle && value.previousElementSibling
        ? new state.JsoupSelection(this.__taskId, [value.previousElementSibling], this.__baseUrl) : null;
    }
    remove() {
      for (const value of this.__values) value instanceof state.NodeHandle && value.remove();
      return this;
    }
    clone() {
      return new state.JsoupSelection(this.__taskId, this.__values.map(value =>
        value instanceof state.NodeHandle ? value.cloneNode(true) : value), this.__baseUrl);
    }
    equals(other) {
      const left = this.__values[0];
      const right = other instanceof state.JsoupSelection ? other.__values[0] : other;
      return left instanceof state.NodeHandle && right instanceof state.NodeHandle
        ? left.isSameNode(right) : left === right;
    }
    getBody() { return this.toString(); }
    toArray() { return this.__values.map((_value, index) => this.__one(index)); }
    toString() { return this.outerHtml() || this.text(); }
    [Symbol.iterator]() { return this.toArray()[Symbol.iterator](); }
  }
state.NodeHandle = NodeHandle;
state.MiniQuery = MiniQuery;
state.JsoupSelection = JsoupSelection;
