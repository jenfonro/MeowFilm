import { performance } from 'node:perf_hooks';
import { ScriptHostError } from '@meowfilm/script-host';
import { isRawJSON, parseJSONText } from '@meowfilm/runtime-bridge/json';
import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';
import { canonicalJSON } from './json-canonical.mjs';

const MAX_NAVIGATION_PAGES = 64;
const FATAL_CODES = new Set(['CANCELLED', 'STALE_SESSION', 'HOST_CLOSED', 'CLOSED', 'DISABLED', 'STARTING']);

const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value) && !isRawJSON(value);
const prop = (value, key) => isObject(value) && Object.hasOwn(value, key) ? value[key] : undefined;
const textOf = (value, key) => {
  const item = prop(value, key);
  return typeof item === 'string' ? item.trim() : '';
};

function pick(value, ...keys) {
  for (const key of keys) {
    const item = prop(value, key);
    let text = '';
    if (typeof item === 'string') text = item.trim();
    else if (typeof item === 'number' && Number.isFinite(item)) text = String(item);
    else if (isRawJSON(item)) text = item.rawJSON.trim();
    if (text.length > 0) return text;
  }
  return '';
}

function pageNumber(value, key) {
  const raw = pick(value, key);
  if (!/^[1-9][0-9]*$/.test(raw)) return 0;
  const parsed = Number(raw);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : 0;
}

function listOf(value) {
  if (Array.isArray(value)) return value.filter(isObject);
  const data = prop(value, 'data');
  for (const candidate of [
    prop(value, 'list'),
    prop(value, 'items'),
    prop(value, 'vod_list'),
    data,
    prop(data, 'list'),
    prop(data, 'vod_list'),
    prop(data, 'items'),
  ]) {
    if (Array.isArray(candidate)) return candidate.filter(isObject);
  }
  if (isObject(data) && (pick(data, 'vod_id', 'vod_play_url', 'play_url', 'playUrl').length > 0 || Array.isArray(prop(data, 'lines')))) {
    return [data];
  }
  if (isObject(value) && (pick(value, 'vod_id', 'vod_play_url', 'play_url', 'playUrl').length > 0 || Array.isArray(prop(value, 'lines')))) {
    return [value];
  }
  return [];
}

function classesOf(value) {
  const data = prop(value, 'data');
  for (const candidate of [
    prop(value, 'class'),
    prop(value, 'classes'),
    prop(data, 'class'),
    prop(data, 'classes'),
    prop(data, 'types'),
    prop(value, 'types'),
  ]) {
    if (Array.isArray(candidate)) return candidate;
  }
  return [];
}

function extractEpisodeId(rawSegment) {
  const trimmed = rawSegment.trim();
  if (!trimmed) return '';
  const separator = trimmed.indexOf('$');
  if (separator < 0) return trimmed;
  const rest = trimmed.slice(separator + 1).trim();
  if (!rest) return '';
  const nextSep = rest.indexOf('$');
  if (nextSep >= 0) {
    const firstPart = rest.slice(0, nextSep).trim();
    if (/^https?:\/\//i.test(firstPart)) return firstPart;
    if (!firstPart) return rest.split('$').map(part => part.trim()).find(Boolean) ?? '';
  }
  return rest;
}

function playCandidates(value) {
  if (Array.isArray(prop(value, 'lines'))) {
    const result = [];
    const seen = new Set();
    for (const line of value.lines) {
      if (!isObject(line) || !Array.isArray(line.episodes)) continue;
      const flag = pick(line, 'flag', 'label', 'id') || '线路1';
      for (const ep of line.episodes) {
        const id = isObject(ep) ? pick(ep, 'playId', 'url', 'id') : typeof ep === 'string' ? extractEpisodeId(ep) : '';
        if (!id) continue;
        const key = `${flag}\0${id}`;
        if (seen.has(key)) continue;
        seen.add(key);
        result.push({ flag, id });
        break;
      }
    }
    return result;
  }
  const from = pick(value, 'vod_play_from', 'play_from', 'playFrom');
  const urls = pick(value, 'vod_play_url', 'play_url', 'playUrl');
  const flags = from.length === 0 ? [] : from.split('$$$');
  const blocks = urls.length === 0 ? [] : urls.split('$$$');
  const result = [];
  const seen = new Set();
  for (let i = 0; i < Math.max(flags.length, blocks.length); i++) {
    const rawFlag = i < flags.length ? flags[i].trim() : '';
    const flag = rawFlag.length > 0 ? rawFlag : `线路${i + 1}`;
    const block = i < blocks.length ? blocks[i].trim() : '';
    if (block.length === 0) continue;
    const hasSubFlags = rawFlag.includes('|||');
    const hasSubBlocks = block.includes('|||');
    const subFlags = hasSubFlags ? rawFlag.split('|||') : [flag];
    const subBlocks = hasSubBlocks ? block.split('|||') : [block];
    for (let j = 0; j < Math.max(subFlags.length, subBlocks.length); j++) {
      const subFlagRaw = j < subFlags.length ? subFlags[j].trim() : '';
      const label = subFlagRaw.length > 0 ? subFlagRaw : (hasSubFlags ? `线路${i + 1}-${j + 1}` : flag);
      const subBlock = j < subBlocks.length ? subBlocks[j].trim() : '';
      if (!subBlock) continue;
      const parts = subBlock.split(/#(?!\/(?:m|w|p)\/i\/)/).map(part => part.trim()).filter(Boolean);
      const id = parts.map(extractEpisodeId).find(Boolean) ?? '';
      if (id.length === 0) continue;
      const key = `${label}\0${id}`;
      if (seen.has(key)) continue;
      seen.add(key);
      result.push({ flag: label, id });
    }
  }
  return result;
}

function playUrl(value) {
  if (typeof value === 'string' && /^https?:\/\//i.test(value.trim())) return value.trim();
  const data = prop(value, 'data');
  for (const item of [
    prop(value, 'url'), prop(value, 'playUrl'), prop(value, 'play_url'),
    data, prop(data, 'url'), prop(data, 'playUrl'), prop(data, 'play_url'),
  ]) {
    if (typeof item === 'string' && /^https?:\/\//i.test(item.trim())) return item.trim();
    if (Array.isArray(item)) {
      for (const entry of item) {
        if (isObject(entry)) {
          const nested = pick(entry, 'url', 'playUrl', 'play_url');
          if (/^https?:\/\//i.test(nested)) return nested;
        }
      }
      for (let i = 1; i < item.length; i += 2) {
        if (typeof item[i] === 'string' && /^https?:\/\//i.test(item[i].trim())) return item[i].trim();
      }
      const strings = item.filter(part => typeof part === 'string').map(part => part.trim()).filter(s => /^https?:\/\//i.test(s));
      if (strings.length) return strings[0];
    } else if (isObject(item)) {
      const single = pick(item, 'url', 'playUrl', 'play_url');
      if (/^https?:\/\//i.test(single)) return single;
      for (const entry of Object.values(item)) {
        if (typeof entry === 'string' && /^https?:\/\//i.test(entry.trim())) return entry.trim();
        if (isObject(entry)) {
          const nested = pick(entry, 'url', 'playUrl', 'play_url');
          if (/^https?:\/\//i.test(nested)) return nested;
        }
      }
    }
  }
  return '';
}

const PROBE_PAN_PATTERN = /夸克|夸父|\bquark\b|\buc\b|uc网盘|优夕|百度|\bbaidu\b|天翼|天意|\btianyi\b|\b189\b|移动|和彩云|逸动|云空间|\bcaiyun\b|\byun139\b|\b139\b|迅雷|xunlei|thunder|光鸭|guangya|123网盘|123pan|阿里|aliyun|alipan|pikpak|蓝奏|lanzou|115网盘|磁力|magnet|torrent/i;

function probeGroupPriority(item) {
  const hint = `${pick(item, 'vod_name', 'title', 'name')} ${pick(item, 'vod_remarks', 'remark')}`.trim();
  return PROBE_PAN_PATTERN.test(hint) ? 1 : 0;
}

function navigationOf(item, currentId = '') {
  if (!isObject(item)) return null;
  const hasPlayable = playCandidates(item).length > 0;
  const itemId = pick(item, 'vod_id', 'vodId', 'id');
  const rawId = prop(item, 'vod_id') ?? prop(item, 'vodId') ?? prop(item, 'id');
  const tag = textOf(item, 'vod_tag').toLowerCase();
  const nav = prop(item, 'vod_navigation');

  if (isObject(nav)) {
    let action = textOf(nav, 'action');
    if (action.length === 0) action = tag === 'folder' ? 'category' : 'detail';
    if (/^[A-Za-z][A-Za-z0-9_-]*$/.test(action)) {
      let payload = prop(nav, 'payload');
      if (!isObject(payload)) {
        const navId = prop(nav, 'id') ?? rawId;
        if (navId !== undefined && navId !== null && String(navId).trim().length > 0) {
          payload = action === 'category' ? { id: navId, page: 1, filter: true, filters: {} } : { id: navId };
        }
      }
      if (isObject(payload)) return { kind: 'navigation', action, payload, itemId };
    }
  }

  if (hasPlayable || itemId.length === 0) return null;

  if (tag === 'folder') {
    return {
      kind: 'folder',
      action: 'category',
      payload: { id: rawId, page: 1, filter: true, filters: {} },
      fallbackAction: 'detail',
      fallbackPayload: { id: rawId, vod_id: rawId },
      itemId,
    };
  }

  if (!Array.isArray(prop(item, 'lines')) && !Array.isArray(prop(item, 'files')) &&
      (currentId.length === 0 || itemId !== currentId)) {
    return {
      kind: 'intermediate',
      action: 'detail',
      payload: { id: rawId, vod_id: rawId },
      itemId,
    };
  }

  return null;
}

function deduplicateCandidates(candidates) {
  const unique = [];
  const seen = new Set();
  for (const candidate of candidates) {
    const key = `${candidate.flag}\0${candidate.id}`;
    if (seen.has(key)) continue;
    seen.add(key);
    unique.push(candidate);
  }
  return unique;
}

/**
 * Canonical home/category/detail/play/search probe for Cat video sources.
 * Samples up to three videos and the first episode of every declared line;
 * a resolved URL is probe evidence only, never actual media playback proof.
 */
const CONFIG_STRONG_SLUGS = new Set([
  'baseset', 'base_set', 'base-set', 'wexconfig', 'wex_config', 'wex-config',
  'configcenter', 'config_center', 'config-center', 'siteconfig', 'site_config', 'site-config',
]);
const CONFIG_GENERIC_SLUGS = new Set(['config', 'setting', 'settings', 'website']);

function configSlugPath(raw) {
  const value = String(raw ?? '').trim();
  const end = value.search(/[?#]/);
  const path = end < 0 ? value : value.slice(0, end);
  let pathname = path;
  if (/^https?:\/\//i.test(path)) {
    try { pathname = new URL(path).pathname; } catch { pathname = ''; }
  }
  const segments = pathname.split('/').filter(Boolean).map(segment => segment.toLowerCase());
  if (segments.length >= 2 && (segments[0] === 'spider' || segments[0] === 'api')) return segments[1];
  if (segments.length === 1 || (segments.length === 2 && /^[0-9]+$/.test(segments[1]))) return segments[0];
  return '';
}

function configSiteKeySlug(siteKey) {
  let key = String(siteKey ?? '').trim().toLowerCase();
  for (const prefix of ['nodejs', 'node', 'cat', 'catvod', 'csp', 'js', 'py', 'spider']) {
    if (key.startsWith(`${prefix}_`) || key.startsWith(`${prefix}-`)) {
      key = key.slice(prefix.length).replace(/^[_-]+/, '');
      break;
    }
  }
  return key;
}

function isConfigSite(siteKey, siteApi, actions) {
  const apiSlug = configSlugPath(siteApi);
  const keySlug = configSiteKeySlug(siteKey);
  if (CONFIG_STRONG_SLUGS.has(apiSlug) || CONFIG_STRONG_SLUGS.has(keySlug)) return true;
  return (CONFIG_GENERIC_SLUGS.has(apiSlug) || CONFIG_GENERIC_SLUGS.has(keySlug)) &&
    !actions.includes('play') && !actions.includes('search');
}

export async function runCatSourceProbe({ invoke, actions, siteApi = '', siteId = '', panPort = null, panProviders, signal, debug } = {}) {
  const startedAt = debug ? performance.now() : 0;
  const actionSet = new Set(actions);
  const steps = [];
  if (isConfigSite(siteId, siteApi, [...actionSet])) {
    return { result: 'skipped', checkedAt: Date.now(), playbackResolved: false, steps: [] };
  }

  function checkAborted() {
    if (signal?.aborted) throw new ScriptHostError('CANCELLED');
  }

  function addStep(operation, status, reason) {
    const step = reason === undefined ? { operation, status } : { operation, status, reason };
    steps.push(step);
    debug?.emit({
      level: status === 'failed' ? 'warn' : 'debug',
      cat: 'film-catalog',
      sub: 'cat.probe',
      event: 'probe.step',
      data: step,
    });
  }

  async function call(operation, payload, { initialDetail = false } = {}) {
    checkAborted();
    if (!actionSet.has(operation)) {
      addStep(operation, 'unsupported', 'CAPABILITY_UNAVAILABLE');
      return null;
    }
    try {
      let value = await invoke(operation, payload, signal);
      checkAborted();
      if (value === null || value === undefined) {
        addStep(operation, 'success');
        return {};
      }
      if (typeof value === 'string') {
        const cleaned = value.replace(/^\uFEFF/, '');
        if (cleaned.trim().length === 0) {
          addStep(operation, 'success');
          return {};
        }
        try { value = parseJSONText(cleaned); }
        catch {
          if (operation === 'play' && /^https?:\/\//i.test(cleaned.trim())) {
            addStep(operation, 'success');
            return { url: cleaned.trim() };
          }
          addStep(operation, 'failed', 'INVALID_RESPONSE');
          return null;
        }
      }
      if (value === null || value === undefined) {
        addStep(operation, 'success');
        return {};
      }
      if (!isObject(value) && !Array.isArray(value)) {
        addStep(operation, 'failed', 'INVALID_RESPONSE');
        return null;
      }
      let scriptFailure = false;
      for (const response of [value, prop(value, 'data')]) {
        if (!isObject(response)) continue;
        const status = isRawJSON(response.statusCode) ? Number(response.statusCode.rawJSON) : response.statusCode;
        const httpFailure = typeof status === 'number' && Number.isFinite(status) && status >= 400;
        if (httpFailure || response.ok === false || response.success === false || textOf(response, 'error').length > 0) {
          const message = pick(response, 'message', 'msg', 'error');
          addStep(
            operation,
            'failed',
            message.length > 0 ? message : httpFailure ? `HTTP_${isRawJSON(response.statusCode) ? response.statusCode.rawJSON : status}` : 'SCRIPT_ERROR',
          );
          // Initial detail keeps HTTP-success bodies (including script errors)
          // for playback-metadata / search fallback; navigation stays strict.
          if (httpFailure || !initialDetail) return null;
          scriptFailure = true;
          break;
        }
      }
      if (!scriptFailure) addStep(operation, 'success');
      return value;
    } catch (error) {
      checkAborted();
      const code = typeof error?.code === 'string' && error.code.length > 0 ? error.code : 'CALL_FAILED';
      if (FATAL_CODES.has(code)) throw error;
      if (code === 'UPSTREAM_HTTP_ERROR' && error?.statusCode === 404) {
        addStep(operation, 'unsupported', 'HTTP_404');
        return null;
      }
      addStep(operation, code === 'CAPABILITY_UNAVAILABLE' ? 'unsupported' : 'failed', code);
      return null;
    }
  }

  async function detailCandidates(detail, requestedId = '') {
    const firstList = listOf(detail);
    const hasNavigation = firstList.some(item => navigationOf(item, requestedId) !== null || isObject(prop(item, 'vod_navigation')));
    if (!hasNavigation) {
      return deduplicateCandidates(firstList.flatMap(item => playCandidates(item)));
    }

    const candidates = [];
    const seen = new Set();
    const initialAncestors = new Set();
    if (requestedId) {
      const rootKey = `detail:${canonicalJSON({ id: requestedId, vod_id: requestedId })}`;
      seen.add(rootKey);
      initialAncestors.add(rootKey);
      seen.add(`detail:${canonicalJSON({ id: requestedId })}`);
      initialAncestors.add(`detail:${canonicalJSON({ id: requestedId })}`);
    }
    const queue = [{
      document: detail,
      action: null,
      payload: null,
      currentId: requestedId,
      previousPage: 0,
      ancestors: initialAncestors,
      pageLists: new Set(),
    }];
    let cursor = 0;
    let scheduledPages = 1;
    let limitReached = false;

    while (cursor < queue.length) {
      checkAborted();
      const page = queue[cursor++];
      // Initial detail errors remain available for search fallback,
      // but the navigation walker never traverses an ok:false document.
      if (prop(page.document, 'ok') === false) continue;
      const list = listOf(page.document);
      const current = pageNumber(page.document, 'page');
      const count = pageNumber(page.document, 'pagecount');
      if (page.action !== null && (page.previousPage > 0 || (current > 0 && count > current))) {
        if (page.previousPage > 0 && current <= page.previousPage) {
          addStep(page.action, 'failed', 'NAVIGATION_PAGE_NOT_ADVANCING');
          continue;
        }
        if (list.length > 0) {
          const signature = canonicalJSON(list);
          if (page.pageLists.has(signature)) {
            addStep(page.action, 'failed', 'NAVIGATION_REPEATED_PAGE');
            continue;
          }
          page.pageLists.add(signature);
        }
      }
      const navEntries = [];
      for (const item of list) {
        const itemCandidates = playCandidates(item);
        if (itemCandidates.length > 0) candidates.push(...itemCandidates);
        const shareUrl = textOf(prop(item, 'vod_navigation'), 'share_url');
        if (shareUrl && parseShare(shareUrl)) candidates.push({ flag: '', id: shareUrl });
        const nav = navigationOf(item, page.currentId);
        if (nav !== null) navEntries.push({ item, nav, priority: probeGroupPriority(item) });
      }
      navEntries.sort((a, b) => a.priority - b.priority);
      for (const { nav } of navEntries) {
        let action = nav.action;
        let payload = nav.payload;
        let key = `${action}:${canonicalJSON(payload)}`;
        if (page.ancestors.has(key)) {
          addStep(action, 'failed', 'NAVIGATION_CYCLE');
          continue;
        }
        if (seen.has(key)) continue;
        seen.add(key);
        if (scheduledPages >= MAX_NAVIGATION_PAGES) {
          if (!limitReached) {
            limitReached = true;
            addStep(action, 'failed', 'NAVIGATION_LIMIT');
          }
          break;
        }
        scheduledPages++;
        let child = await call(action, payload);
        if (nav.kind === 'folder' && (child === null || listOf(child).length === 0) && nav.fallbackAction) {
          const fallbackKey = `${nav.fallbackAction}:${canonicalJSON(nav.fallbackPayload)}`;
          if (!page.ancestors.has(fallbackKey) && !seen.has(fallbackKey) && scheduledPages < MAX_NAVIGATION_PAGES) {
            seen.add(fallbackKey);
            scheduledPages++;
            action = nav.fallbackAction;
            payload = nav.fallbackPayload;
            key = fallbackKey;
            child = await call(action, payload);
          }
        }
        if (child !== null) {
          const ancestors = new Set(page.ancestors);
          ancestors.add(key);
          queue.push({
            document: child,
            action,
            payload,
            currentId: nav.itemId || page.currentId,
            previousPage: 0,
            ancestors,
            pageLists: new Set(),
          });
        }
      }
      if (limitReached) break;
      if (page.action !== null && isObject(page.payload) && list.length > 0 && current > 0 && count > current) {
        const next = { ...page.payload };
        if (Object.hasOwn(next, 'pg')) next.pg = current + 1;
        if (Object.hasOwn(next, 'page') || !Object.hasOwn(next, 'pg')) next.page = current + 1;
        const key = `${page.action}:${canonicalJSON(next)}`;
        if (seen.has(key)) {
          addStep(page.action, 'failed', 'NAVIGATION_CYCLE');
          continue;
        }
        seen.add(key);
        if (scheduledPages >= MAX_NAVIGATION_PAGES) {
          if (!limitReached) {
            limitReached = true;
            addStep(page.action, 'failed', 'NAVIGATION_LIMIT');
          }
          break;
        }
        scheduledPages++;
        const following = await call(page.action, next);
        if (following !== null) {
          queue.push({ ...page, document: following, payload: next, previousPage: current });
        }
      }
    }
    return deduplicateCandidates(candidates);
  }

  async function probePanShare(share) {
    if (!(panPort !== null && panProviders?.[share.provider] === true)) {
      addStep('play', 'unsupported', 'PAN_RESOLVER_UNAVAILABLE');
      return false;
    }
    const listReply = await panPort.list({ provider: share.provider,
      share: { url: share.url, password: share.password ?? '' } }, { signal });
    if (listReply?.ok === false) {
      if (FATAL_CODES.has(listReply.code)) throw new ScriptHostError(listReply.code);
      addStep('play', 'failed', listReply.code);
      return false;
    }
    const files = Array.isArray(listReply?.value?.files) ? listReply.value.files : [];
    if (listReply?.ok !== true || files.length === 0) {
      addStep('play', 'empty', 'EMPTY_LIST');
      return false;
    }
    const file = files.find(item => typeof item?.playId === 'string' && item.playId.length > 0);
    if (!file) { addStep('play', 'empty', 'EMPTY_LIST'); return false; }
    const playReply = await panPort.play({ provider: share.provider, id: file.playId,
      flag: typeof listReply.value?.flag === 'string' ? listReply.value.flag : '' }, { signal });
    if (playReply?.ok === false) {
      if (FATAL_CODES.has(playReply.code)) throw new ScriptHostError(playReply.code);
      addStep('play', 'failed', playReply.code);
      return false;
    }
    if (playReply?.ok !== true) { addStep('play', 'empty', 'MISSING_PLAY_URL'); return false; }
    if (playUrl(playReply.value)) return true;
    addStep('play', 'empty', 'MISSING_PLAY_URL');
    return false;
  }

  async function tryPlay(items) {
    let missing = false;
    const videos = items.filter(isObject).slice(0, 3);
    for (const video of videos) {
      checkAborted();
      let candidates = playCandidates(video);
      if (candidates.length === 0) {
        const id = pick(video, 'vod_id', 'vodId', 'id', 'ID');
        if (id.length === 0) {
          addStep('detail', 'empty', 'MISSING_VIDEO_ID');
          continue;
        }
        const detail = await call('detail', { id, vod_id: id }, { initialDetail: true });
        if (detail === null) continue;
        candidates = await detailCandidates(detail, id);
        if (candidates.length === 0) {
          missing = true;
          addStep('detail', 'empty', 'MISSING_PLAY_METADATA');
          continue;
        }
      }
      for (const candidate of candidates) {
        const directShare = parseShare(candidate.id);
        if (directShare) {
          if (await probePanShare(directShare)) return { ok: true, missing };
          continue;
        }
        const reply = await call('play', { flag: candidate.flag, id: candidate.id, siteApi });
        if (reply === null) continue;
        const url = playUrl(reply);
        const share = parseShare(url);
        if (share) { if (await probePanShare(share)) return { ok: true, missing }; continue; }
        if (url.length > 0) return { ok: true, missing };
        addStep('play', 'empty', 'MISSING_PLAY_URL');
      }
    }
    return { ok: false, missing };
  }

  debug?.emit({
    level: 'debug',
    cat: 'film-catalog',
    sub: 'cat.probe',
    event: 'probe.start',
    data: { siteApi, actions: [...actionSet] },
  });

  const home = await call('home', {});
  let category = null;
  if (home !== null) {
    const id = classesOf(home)
      .map(item => pick(item, 'type_id', 'tid', 'id', 'typeId'))
      .find(value => value.length > 0) ?? '0';
    category = await call('category', { id, page: 1, filter: true, filters: {} });
  }
  const categoryItems = category !== null ? listOf(category).slice(0, 10) : [];
  if (category !== null && categoryItems.length === 0) addStep('category', 'empty', 'EMPTY_LIST');
  const categoryPlay = categoryItems.length > 0 ? await tryPlay(categoryItems) : { ok: false, missing: false };
  const searchForPlay = category === null || categoryItems.length === 0 || (!categoryPlay.ok && categoryPlay.missing);
  const search = searchForPlay || categoryPlay.ok ? await call('search', { wd: '斗破', page: 1 }) : null;
  const searchItems = search !== null ? listOf(search) : [];
  if (search !== null && searchItems.length === 0) addStep('search', 'empty', 'EMPTY_LIST');
  const searchPlay = searchForPlay && searchItems.length > 0 ? await tryPlay(searchItems) : { ok: false, missing: false };
  const result = categoryPlay.ok
    ? (search !== null ? 'valid' : 'search_error')
    : searchPlay.ok
      ? (categoryPlay.missing ? 'valid' : 'category_error')
      : 'invalid';
  checkAborted();
  const output = {
    result,
    checkedAt: Date.now(),
    playbackResolved: categoryPlay.ok || searchPlay.ok,
    steps,
  };
  debug?.emit({
    level: 'debug',
    cat: 'film-catalog',
    sub: 'cat.probe',
    event: 'probe.end',
    durationMs: debug ? performance.now() - startedAt : undefined,
    data: {
      siteApi,
      result: output.result,
      playbackResolved: output.playbackResolved,
      stepCount: steps.length,
    },
  });
  return output;
}
