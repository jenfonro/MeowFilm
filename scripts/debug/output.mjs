import { mkdirSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { createHash } from 'node:crypto';

const urlPattern = /https?:\/\/[^\s"'<>)\]]+/g;
function externalUrl(value) {
  try { const url = new URL(value); return !['127.0.0.1', 'localhost', '[::1]', '::1'].includes(url.hostname); } catch { return false; }
}
function digest(url) { return `url#sha256:${createHash('sha256').update(url).digest('hex').slice(0, 12)}`; }
function redactText(text) { return text.replace(urlPattern, url => externalUrl(url) ? digest(url) : url); }
export function redactUrls(value) {
  if (typeof value === 'string') return redactText(value);
  if (Array.isArray(value)) return value.map(item => typeof item === 'string' ? redactText(item) : redactUrls(item));
  if (value && typeof value === 'object') {
    const result = Object.fromEntries(Object.entries(value).map(([key, item]) => [key, redactUrls(item)]));
    if (Array.isArray(result.site) && typeof result.site[1] === 'string') result.site[1] = redactText(result.site[1]);
    return result;
  }
  return value;
}
export function project(value, paths) {
  if (!paths) return value;
  const output = {};
  for (const path of paths.split(',').filter(Boolean)) {
    let current = value;
    for (const part of path.split('.')) current = part === 'length' ? current?.length : /^-\d+$/.test(part) ? current?.at(Number(part)) : current?.[part];
    output[path] = current;
  }
  return output;
}
export function output(value, { out, select, redactUrls: redact = false } = {}) {
  const result = project(redact ? redactUrls(value) : value, select);
  const text = `${JSON.stringify(result, null, 2)}\n`;
  if (out) { const path = resolve(out); mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, text, 'utf8'); }
  else process.stdout.write(text);
  return result;
}
