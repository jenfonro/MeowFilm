import fontoxpath from 'fontoxpath';
import { DOMParser } from 'linkedom';
import { sourceFault, sourceObject, sourceRequire } from './errors.js';

const { evaluateXPathToNodes, evaluateXPathToStrings } = fontoxpath;
const htmlType = 'text/html';
const semanticAttributes = new Set([
  'text', 'textnodes', 'owntext', 'html', 'outerhtml', 'all', 'href', 'src',
]);
const htmlTags = new Set([
  'a', 'article', 'aside', 'b', 'body', 'br', 'button', 'dd', 'div', 'dl', 'dt',
  'em', 'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'head', 'header',
  'html', 'i', 'iframe', 'img', 'input', 'label', 'li', 'link', 'main', 'meta',
  'nav', 'ol', 'option', 'p', 'script', 'section', 'select', 'small', 'source',
  'span', 'strong', 'style', 'table', 'tbody', 'td', 'textarea', 'th', 'thead',
  'title', 'tr', 'ul', 'video',
]);
const cssIdentifier = value => String(value).replace(
  /(^-?\d)|(^-$)|[^\w\u0080-\uFFFF-]/gu,
  character => `\\${character.codePointAt(0).toString(16)} `,
);
export function parseMarkup(value) {
  const source = typeof value === 'string' ? value : String(value ?? '');
  return new DOMParser().parseFromString(source, htmlType);
}

export function isDomNode(value) {
  return Boolean(value && typeof value === 'object' && Number.isInteger(value.nodeType));
}

export function domText(node, direct = false) {
  if (!isDomNode(node)) return String(node ?? '');
  if (!direct) {
    const text = value => {
      if (!isDomNode(value)) return String(value ?? '');
      if (value.textContent !== null && value.textContent !== undefined) {
        return String(value.textContent);
      }
      if (value.nodeType === 3) return String(value.nodeValue ?? '');
      return [...(value.childNodes ?? [])].map(text).join('');
    };
    return text(node).trim();
  }
  return [...(node.childNodes ?? [])]
    .filter(child => child.nodeType === 3)
    .map(child => child.nodeValue ?? '')
    .join('')
    .trim();
}

export function domHTML(node, outer = false) {
  if (!isDomNode(node)) return String(node ?? '');
  if (node.nodeType === 3) return String(node.nodeValue ?? '');
  return String(outer ? node.outerHTML ?? node.toString?.() ?? '' : node.innerHTML ?? '');
}

function normalizeSelector(input) {
  let selector = String(input ?? '').trim();
  if (selector.startsWith('@css:')) selector = selector.slice(5).trim();
  if (selector.startsWith('body&&')) selector = selector.slice(6).trim();
  const legacySelection = /((?:\.-?\d+(?::-?\d*)?|!-?\d+(?::-?\d+)*|:-?\d*(?::-?\d*)?|\[\s*-?\d*\s*:\s*-?\d*\s*\]))$/
    .exec(selector)?.[1] ?? '';
  const legacyBody = legacySelection ? selector.slice(0, -legacySelection.length) : selector;
  if (legacyBody.startsWith('tag.')) selector = legacyBody.slice(4) + legacySelection;
  else if (selector.startsWith('class.')) {
    selector = legacyBody.slice(6).trim().split(/[\s.]+/).filter(Boolean)
      .map(name => `.${cssIdentifier(name)}`).join('');
    selector += legacySelection;
  }
  else if (legacyBody.startsWith('id.')) selector = `#${cssIdentifier(legacyBody.slice(3))}${legacySelection}`;
  else if (selector.startsWith('text.')) {
    selector = `*:contains(${JSON.stringify(selector.slice(5))})`;
  }
  else if (selector === 'children') selector = ':scope > *';
  return selector || ':scope';
}

function splitAtSigns(rule) {
  const source = String(rule ?? '').trim();
  const parts = [];
  let start = 0, depth = 0, quote = '';
  for (let index = 0; index < source.length; index++) {
    const character = source[index];
    if (quote) {
      if (character === '\\') index++;
      else if (character === quote) quote = '';
      continue;
    }
    if (character === '"' || character === "'") quote = character;
    else if (character === '[' || character === '(') depth++;
    else if (character === ']' || character === ')') depth--;
    else if (character === '@' && source[index - 1] !== '/' && source[index - 1] !== '|' && depth === 0 && index > start) {
      parts.push(source.slice(start, index));
      start = index + 1;
    }
  }
  parts.push(source.slice(start));
  return parts;
}

const attributeNames = new Set([...semanticAttributes, 'title', 'alt', 'value', 'style', 'content',
  'name', 'type', 'id', 'class', 'placeholder', 'rel', 'target', 'action', 'url', 'data-src',
  'data-original', 'data-url']);
const isAttrToken = (token, allowTagCollisions = true, rootNode = null) => {
  const lower = token.trim().toLowerCase();
  if (!lower) return false;
  if (!allowTagCollisions && htmlTags.has(lower)) return lower === 'html' && rootNode?.nodeType !== 9;
  return attributeNames.has(lower) || /^data-[\w-]+$/i.test(lower);
};
const parseAttrs = raw => raw.split('|').map(v => v.trim()).filter(Boolean);

function selectorSegment(value) {
  const segment = value.trim();
  return /[.#[:!>+~\s]/.test(segment) || /^(?:children|body&&)/.test(segment) ||
    htmlTags.has(segment.toLowerCase());
}

function splitAttribute(rule, root) {
  let source = String(rule ?? '').trim();
  if (source.startsWith('@css:')) source = source.slice(5).trim();
  if (source.startsWith('/') || /^@xpath:/i.test(source)) return { stages: [source], attributes: [] };
  const hadLeadingAt = source.startsWith('@');
  if (hadLeadingAt) source = source.slice(1).trim();
  const parts = splitAtSigns(source);
  if (parts.length === 1) {
    const candidateAttrs = parseAttrs(source.replace(/\|@/g, '|'));
    if (candidateAttrs.length && candidateAttrs.every(t => isAttrToken(t, hadLeadingAt, root))) {
      return { stages: [':scope'], attributes: candidateAttrs };
    }
    return { stages: [source], attributes: [] };
  }
  const selectors = [parts.shift()];
  while (parts.length) {
    if (parts.length === 1) {
      const tailAttrs = parseAttrs(parts[0].replace(/\|@/g, '|'));
      if (tailAttrs.length && tailAttrs.every(t => isAttrToken(t, true, root))) break;
    }
    if (!selectorSegment(parts[0])) break;
    selectors.push(parts.shift());
  }
  return { stages: selectors, attributes: parts.flatMap(v => parseAttrs(v.replace(/\|@/g, '|'))) };
}

function splitSelectorList(value) {
  const input = String(value);
  const result = [];
  let start = 0, square = 0, round = 0, quote = '';
  for (let index = 0; index < input.length; index++) {
    const character = input[index];
    if (quote) {
      if (character === '\\') index++;
      else if (character === quote) quote = '';
      continue;
    }
    if (character === '"' || character === "'") quote = character;
    else if (character === '[') square++;
    else if (character === ']') square--;
    else if (character === '(') round++;
    else if (character === ')') round--;
    else if (square === 0 && round === 0 &&
        (character === ',' ||
          character === '|' && input[index - 1] !== '|' && input[index + 1] !== '|' ||
          character === '&' && input[index - 1] !== '&' && input[index + 1] !== '&')) {
      result.push(input.slice(start, index));
      start = index + 1;
    }
  }
  result.push(input.slice(start));
  return result.map(item => item.trim()).filter(Boolean);
}

function selectorPlan(input) {
  let selector = normalizeSelector(input);
  const contains = [];
  selector = selector.replace(/:contains\(\s*(?:(["'])(.*?)\1|([^)]*))\s*\)/g,
    (_match, _quote, quoted, plain) => {
      contains.push(String(quoted ?? plain ?? ''));
      return '';
    });
  let selection = null;
  const match = /^(.*?)(?::eq\((-?\d+)\)|\.(-?\d+)|!(-?\d+(?::-?\d+)*)|:(first|last)|:(lt|gt)\((-?\d+)\)|\.(-?\d+):(-?\d*)|:(-?\d*):(-?\d*)|\[\s*(-?\d*)\s*:\s*(-?\d*)\s*\])$/
    .exec(selector);
  if (match && match[1].trim() && !/[>\s+~]$/.test(match[1])) {
    selector = match[1];
    if (match[2] !== undefined || match[3] !== undefined) {
      selection = { kind: 'index', value: Number(match[2] ?? match[3]) };
    } else if (match[4] !== undefined) {
      selection = { kind: 'exclude', values: match[4].split(':').filter(Boolean).map(Number) };
    } else if (match[5]) {
      selection = { kind: 'index', value: match[5] === 'first' ? 0 : -1 };
    } else if (match[6]) {
      selection = { kind: match[6], value: Number(match[7]) };
    } else if (match[8] !== undefined) {
      selection = {
        kind: 'slice',
        start: Number(match[8]),
        end: match[9] === '' ? null : Number(match[9]),
      };
    } else if (match[10] !== undefined) {
      selection = {
        kind: 'slice',
        start: match[10] === '' ? null : Number(match[10]),
        end: match[11] === '' ? null : Number(match[11]),
      };
    } else {
      selection = {
        kind: 'slice',
        start: match[12] === '' ? null : Number(match[12]),
        end: match[13] === '' ? null : Number(match[13]),
      };
    }
  }
  return { selector: selector.trim() || ':scope', contains, selection };
}

function applySelection(nodes, selection) {
  if (!selection) return nodes;
  if (selection.kind === 'exclude') {
    const excluded = new Set(selection.values.map(v => v < 0 ? nodes.length + v : v));
    return nodes.filter((_node, at) => !excluded.has(at));
  }
  const index = selection.value < 0 ? nodes.length + selection.value : selection.value;
  if (selection.kind === 'index') return index >= 0 && index < nodes.length ? [nodes[index]] : [];
  if (selection.kind === 'lt') {
    const end = selection.value < 0 ? Math.max(0, nodes.length + selection.value) : selection.value;
    return nodes.slice(0, end);
  }
  if (selection.kind === 'gt') {
    const start = selection.value < 0 ? nodes.length + selection.value : selection.value;
    return nodes.slice(start + 1);
  }
  if (selection.kind === 'slice') {
    return nodes.slice(selection.start ?? 0, selection.end ?? nodes.length);
  }
  return nodes;
}

function queryCSSSingle(root, input) {
  const { selector, contains, selection } = selectorPlan(input);
  try {
    let queried = selector === ':scope' ? [root] : [...root.querySelectorAll(selector)];
    for (const value of contains) queried = queried.filter(node => domText(node).includes(value));
    return applySelection(queried, selection);
  } catch { throw sourceFault('UNSUPPORTED_RULE'); }
}

function queryCSS(root, input) {
  const values = splitSelectorList(input).flatMap(selector => queryCSSSingle(root, selector));
  return [...new Set(values)];
}

function queryXPath(root, expression) {
  try {
    const documentElement = root.nodeType === 9
      ? root.documentElement
      : root.ownerDocument?.documentElement;
    const defaultNamespace = documentElement?.namespaceURI ?? root.namespaceURI ?? null;
    const options = {
      namespaceResolver(prefix) {
        if (prefix === '') return defaultNamespace;
        return root.lookupNamespaceURI?.(prefix) ??
          documentElement?.lookupNamespaceURI?.(prefix) ?? null;
      },
    };
    let nodes;
    try { nodes = evaluateXPathToNodes(expression, root, null, null, options); }
    catch { return evaluateXPathToStrings(expression, root, null, null, options); }
    if (nodes.length) {
      return nodes.map(node => node?.nodeType === 2
        ? String(node.value ?? node.nodeValue ?? '')
        : node);
    }
    return evaluateXPathToStrings(expression, root, null, null, options);
  } catch { throw sourceFault('UNSUPPORTED_RULE'); }
}

export function queryDom(root, rule) {
  sourceRequire(isDomNode(root));
  const { stages, attributes } = splitAttribute(rule, root);
  let nodes = [root];
  for (const stage of stages) {
    const trimmed = stage.trim();
    const expression = trimmed.replace(/^@xpath:/i, '').trim();
    const isXpath = /^@xpath:/i.test(trimmed) || expression.startsWith('/');
    const next = [];
    const seen = new Set();
    for (const current of nodes) {
      if (!isDomNode(current)) continue;
      const matched = isXpath ? queryXPath(current, expression) : queryCSS(current, trimmed);
      for (const item of matched) {
        if (seen.has(item)) continue;
        seen.add(item);
        next.push(item);
      }
    }
    nodes = next;
    if (!nodes.length) break;
  }
  if (!attributes.length) return nodes;
  return nodes.map(node => {
    if (!isDomNode(node)) return String(node ?? '');
    for (const key of attributes) {
      let value;
      const semantic = key.toLowerCase();
      if (semantic === 'text') value = domText(node);
      else if (semantic === 'textnodes' || semantic === 'owntext') value = domText(node, true);
      else if (semantic === 'html') value = domHTML(node);
      else if (semantic === 'outerhtml' || semantic === 'all') value = domHTML(node, true);
      else if (semantic === 'href') value = node.getAttribute?.('href') ?? node.href ?? '';
      else if (semantic === 'src') value = node.getAttribute?.('src') ?? node.src ?? '';
      else value = node.getAttribute?.(key) ?? '';
      if (value !== '') return value;
    }
    return '';
  });
}

export function htmlToText(value) {
  const document = parseMarkup(String(value ?? '').replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/(?:p|div|li|tr|h[1-6]|blockquote)\s*>/gi, '\n'));
  for (const element of document.querySelectorAll('script,style,noscript')) element.remove();
  return domText(document).replace(/\r\n/g, '\n').replace(/\u00a0/g, ' ')
    .replace(/[ \t]+\n/g, '\n').replace(/\n[ \t]+/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
}

export class DocumentRegistry {
  #next = 0;
  #nodes = new Map();
  #nodeIds = new WeakMap();
  #documents = new Map();
  #store(node, documentId) {
    const existing = this.#nodeIds.get(node);
    if (existing !== undefined) return existing;
    const id = ++this.#next;
    this.#nodes.set(id, { node, documentId });
    this.#nodeIds.set(node, id);
    return id;
  }

  #entry(id) {
    sourceRequire(Number.isSafeInteger(id) && id > 0);
    const entry = this.#nodes.get(id);
    if (!entry) throw sourceFault('INVALID_ARGUMENT');
    return entry;
  }

  parse(markup) {
    const document = parseMarkup(markup);
    const documentId = ++this.#next;
    this.#documents.set(documentId, document);
    const rootId = this.#store(document, documentId);
    return { documentId, rootId };
  }

  release(documentId) {
    if (!this.#documents.delete(documentId)) return false;
    for (const [id, entry] of this.#nodes) {
      if (entry.documentId !== documentId) continue;
      this.#nodeIds.delete(entry.node);
      this.#nodes.delete(id);
    }
    return true;
  }

  operation(name, input) {
    sourceObject(input);
    switch (name) {
      case 'parse': return this.parse(String(input.html ?? ''));
      case 'release': return this.release(input.documentId);
      case 'query': {
        const owner = this.#entry(input.nodeId);
        return queryDom(owner.node, String(input.selector ?? ''))
          .map(value => isDomNode(value)
            ? { nodeId: this.#store(value, owner.documentId), kind: 'node' }
            : { value: String(value ?? ''), kind: 'value' });
      }
      case 'text': return domText(this.#entry(input.nodeId).node, input.direct === true);
      case 'setText': {
        const entry = this.#entry(input.nodeId);
        const node = entry.node;
        sourceRequire('textContent' in node);
        node.textContent = String(input.text ?? '');
        return true;
      }
      case 'html': return domHTML(this.#entry(input.nodeId).node, input.outer === true);
      case 'attr': {
        const node = this.#entry(input.nodeId).node;
        if (typeof node.getAttribute !== 'function') return null;
        const name = String(input.name ?? '');
        return node.hasAttribute?.(name) === false ? null : node.getAttribute(name);
      }
      case 'hasAttr':
        return Boolean(this.#entry(input.nodeId).node.hasAttribute?.(String(input.name ?? '')));
      case 'setAttr': {
        const entry = this.#entry(input.nodeId);
        const node = entry.node;
        sourceRequire(typeof node.setAttribute === 'function');
        const name = String(input.name ?? '');
        const value = String(input.value ?? '');
        node.setAttribute(name, value);
        return true;
      }
      case 'removeAttr': {
        const entry = this.#entry(input.nodeId);
        const node = entry.node;
        const name = String(input.name ?? '');
        node.removeAttribute?.(name);
        return true;
      }
      case 'tagName': return String(this.#entry(input.nodeId).node.tagName ?? '');
      case 'prop': {
        const entry = this.#entry(input.nodeId);
        const node = entry.node;
        const property = String(input.name ?? '');
        sourceRequire([
          'tagName', 'nodeName', 'nodeType', 'nodeValue',
          'textContent', 'innerHTML', 'outerHTML',
          'value', 'checked', 'selected', 'disabled', 'id', 'className',
          'href', 'src', 'name', 'type',
        ].includes(property));
        if (Object.hasOwn(input, 'value')) {
          sourceRequire(!['tagName', 'nodeName', 'nodeType', 'outerHTML'].includes(property));
          if (property === 'textContent') {
            return this.operation('setText', { nodeId: input.nodeId, text: input.value });
          }
          if (property === 'innerHTML') {
            return this.operation('setHtml', { nodeId: input.nodeId, html: input.value });
          }
          node[property] = input.value;
          return true;
        }
        const value = node[property];
        return value === undefined || value === null ? null
          : typeof value === 'boolean' || typeof value === 'number' ? value : String(value);
      }
      case 'matches': {
        const node = this.#entry(input.nodeId).node;
        try { return Boolean(node.matches?.(String(input.selector ?? ''))); }
        catch { throw sourceFault('UNSUPPORTED_RULE'); }
      }
      case 'closest': {
        const entry = this.#entry(input.nodeId);
        let node;
        try { node = entry.node.closest?.(String(input.selector ?? '')); }
        catch { throw sourceFault('UNSUPPORTED_RULE'); }
        return node ? { nodeId: this.#store(node, entry.documentId), kind: 'node' } : null;
      }
      case 'setHtml': {
        const entry = this.#entry(input.nodeId);
        const node = entry.node;
        sourceRequire('innerHTML' in node);
        node.innerHTML = String(input.html ?? '');
        return true;
      }
      case 'clone': {
        const owner = this.#entry(input.nodeId);
        sourceRequire(typeof owner.node.cloneNode === 'function');
        const node = owner.node.cloneNode(input.deep === true);
        return { nodeId: this.#store(node, owner.documentId), kind: 'node' };
      }
      case 'create': {
        const owner = this.#entry(input.nodeId);
        const document = this.#documents.get(owner.documentId);
        const tag = String(input.tag ?? 'div');
        const node = document.createElement(tag);
        return { nodeId: this.#store(node, owner.documentId), kind: 'node' };
      }
      case 'createText': {
        const owner = this.#entry(input.nodeId);
        const document = this.#documents.get(owner.documentId);
        const text = String(input.text ?? '');
        const node = document.createTextNode(text);
        return { nodeId: this.#store(node, owner.documentId), kind: 'node' };
      }
      case 'append': {
        const ownerEntry = this.#entry(input.nodeId);
        const childEntry = this.#entry(input.childId);
        sourceRequire(ownerEntry.documentId === childEntry.documentId);
        ownerEntry.node.appendChild(childEntry.node);
        return true;
      }
      case 'replace': {
        const ownerEntry = this.#entry(input.nodeId);
        const childEntry = this.#entry(input.childId);
        sourceRequire(ownerEntry.documentId === childEntry.documentId &&
          ownerEntry.node !== childEntry.node);
        const parent = ownerEntry.node.parentNode;
        if (!parent) return true;
        parent.replaceChild(childEntry.node, ownerEntry.node);
        return true;
      }
      case 'remove': {
        const entry = this.#entry(input.nodeId);
        entry.node.remove?.();
        return true;
      }
      case 'contains': {
        const owner = this.#entry(input.nodeId).node;
        const child = this.#entry(input.childId).node;
        return Boolean(owner.contains?.(child));
      }
      case 'parent': {
        const entry = this.#entry(input.nodeId);
        const parent = entry.node.parentNode;
        return parent ? { nodeId: this.#store(parent, entry.documentId), kind: 'node' } : null;
      }
      case 'next':
      case 'previous': {
        const entry = this.#entry(input.nodeId);
        const node = name === 'next' ? entry.node.nextElementSibling : entry.node.previousElementSibling;
        return node ? { nodeId: this.#store(node, entry.documentId), kind: 'node' } : null;
      }
      case 'children':
      case 'childNodes': {
        const entry = this.#entry(input.nodeId);
        const values = name === 'children' ? entry.node.children : entry.node.childNodes;
        return [...(values ?? [])].map(node => ({
          nodeId: this.#store(node, entry.documentId), kind: 'node',
        }));
      }
      case 'classList': {
        const entry = this.#entry(input.nodeId);
        const node = entry.node;
        const operation = String(input.operation ?? 'contains');
        const token = String(input.token ?? '');
        sourceRequire(/^[^\s]+$/.test(token));
        if (operation === 'contains') return Boolean(node.classList?.contains(token));
        let result;
        if (operation === 'add') {
          node.classList?.add(token);
          result = true;
        } else if (operation === 'remove') {
          node.classList?.remove(token);
          result = true;
        } else if (operation === 'toggle') {
          result = Boolean(Object.hasOwn(input, 'force')
            ? node.classList?.toggle(token, Boolean(input.force))
            : node.classList?.toggle(token));
        } else {
          throw sourceFault('UNSUPPORTED_RULE');
        }
        return result;
      }
      default: throw sourceFault('UNSUPPORTED_RULE');
    }
  }

  close() {
    this.#nodes.clear();
    this.#nodeIds = new WeakMap();
    this.#documents.clear();
  }
}
