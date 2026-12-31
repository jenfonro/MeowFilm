import { parseShare } from '@meowfilm/runtime-bridge/pan-resource';
import { fail, identity, isIdentifier, object, text } from './identity.js';
import { normalizeDetail } from './recognition.js';

const MAX_DEPTH = 6;
const CONCURRENCY = 8;
const MAX_CHILDREN_PER_GROUP = 24;
const MAX_TOTAL_EXPANSIONS = 64;

const FATAL_CODES = new Set(['CANCELLED', 'CLOSED', 'STALE_SOURCE']);
const CATEGORY_UNSUPPORTED_CODES = new Set(['UNSUPPORTED_OPERATION', 'CAPABILITY_UNAVAILABLE']);

const HOSTED_PAN_MATCHERS = [
  ['quark', /夸克|夸父|\bquark\b/i],
  ['uc', /\buc\b|uc网盘|优夕/i],
  ['baidu', /百度|\bbaidu\b/i],
  ['tianyi', /天翼|天意|\btianyi\b|\b189\b/i],
  ['yidong', /移动|和彩云|逸动|云空间|\bcaiyun\b|\byun139\b|\b139\b/i],
];

const UNHOSTED_PAN_MATCHER = /迅雷|xunlei|thunder|光鸭|guangya|123网盘|123pan|阿里|aliyun|alipan|pikpak|蓝奏|lanzou|115网盘|磁力|magnet|torrent/i;
const PAN_PREFIX_NAMES = { quark: '夸克', uc: 'UC', baidu: '百度', tianyi: '天翼', yidong: '移动' };

function visitKey(action, payload) {
  if (action === 'detail' && object(payload) && payload.id !== undefined) {
    const keys = Object.keys(payload);
    if (keys.length === 1 || (keys.length === 2 && payload.vod_id !== undefined && String(payload.vod_id) === String(payload.id))) {
      return `detail:${String(payload.id)}`;
    }
  }
  const normalizedPayload = object(payload) && payload.id !== undefined
    ? { ...payload, id: String(payload.id) }
    : payload;
  return `${action}:${identity(normalizedPayload)}`;
}

function classifyGroupPriority(nav, panSettings) {
  const hint = `${nav.name ?? ''} ${nav.remark ?? ''}`.trim();
  for (const [provider, pattern] of HOSTED_PAN_MATCHERS) {
    if (pattern.test(hint)) {
      return panSettings?.providers?.[provider] === true ? 1 : 2;
    }
  }
  if (UNHOSTED_PAN_MATCHER.test(hint)) return 3;
  return 0;
}

function extractLineShare(line) {
  if (!Array.isArray(line?.episodes) || line.episodes.length === 0) return null;
  let shared = null;
  for (const ep of line.episodes) {
    const share = ep?.share ?? (typeof (ep?.playId ?? ep?.id) === 'string' ? parseShare(ep.playId ?? ep.id) : null);
    if (!share?.provider || !share?.shareId) return null;
    if (!shared) {
      shared = share;
    } else if (shared.provider !== share.provider || shared.shareId !== share.shareId) {
      return null;
    }
  }
  return shared;
}

function buildReadablePanLabel(line, share, context, rootTitle) {
  const currentLabel = text(line.label);
  const genericPanLabel = /^(?:夸克|UC|百度|天翼|移动|quark|baidu|tianyi|yidong)[-_][A-Za-z0-9_-]+$/i.test(currentLabel) ||
    /^线路\d+(?:-\d+)?$/.test(currentLabel);
  if (!genericPanLabel && currentLabel) return currentLabel;
  const candidateName = text(context?.name);
  const candidateRemark = text(context?.remark);
  let readable = '';
  if (candidateName && candidateName !== rootTitle && !/网盘$|云盘$/.test(candidateName)) {
    readable = candidateRemark && !candidateName.includes(candidateRemark)
      ? `${candidateName} · ${candidateRemark}`
      : candidateName;
  } else if (candidateRemark && !/^\d+条$/.test(candidateRemark)) {
    readable = candidateRemark;
  }
  if (!readable) return currentLabel || `${PAN_PREFIX_NAMES[share.provider] ?? share.provider}-${share.shareId}`;
  const prefix = PAN_PREFIX_NAMES[share.provider] ?? currentLabel.split(/[-_]/, 1)[0] ?? share.provider;
  if (readable.toLowerCase().startsWith(prefix.toLowerCase())) return readable;
  return `${prefix} · ${readable}`;
}

async function runConcurrent(tasks, limit, signal, worker) {
  let cursor = 0;
  const results = new Array(tasks.length);
  const count = Math.min(limit, tasks.length);
  await Promise.all(Array.from({ length: count }, async () => {
    while (cursor < tasks.length) {
      if (signal?.aborted) throw fail('CANCELLED');
      const index = cursor++;
      results[index] = await worker(tasks[index], index);
    }
  }));
  return results;
}

function interleaveByGroup(entries) {
  const tiers = new Map();
  for (const entry of entries) {
    if (!tiers.has(entry.priority)) tiers.set(entry.priority, new Map());
    const byGroup = tiers.get(entry.priority);
    if (!byGroup.has(entry.groupKey)) byGroup.set(entry.groupKey, []);
    byGroup.get(entry.groupKey).push(entry);
  }
  const ordered = [];
  for (const priority of [...tiers.keys()].sort((a, b) => a - b)) {
    const queues = [...tiers.get(priority).values()];
    let index = 0;
    let remaining = true;
    while (remaining) {
      remaining = false;
      for (const queue of queues) {
        if (index < queue.length) {
          ordered.push(queue[index]);
          remaining = true;
        }
      }
      index++;
    }
  }
  return ordered;
}

/**
 * Expands multi-level CatVod folder / navigation / intermediate detail nodes
 * into a single canonical detail payload while preserving title, remark and
 * deduplicated playable lines. Driven solely by the shared producer signal.
 */
export async function expandDetailNavigation({
  source,
  detailId,
  initialRaw,
  fetchAction,
  signal,
  panSettings = { providers: {} },
}) {
  if (signal?.aborted) throw fail('CANCELLED');
  const initialSource = { ...source, detailId };
  const initialNormalized = normalizeDetail(initialRaw, { source: initialSource, panSettings });
  const rootTitle = text(initialNormalized.rawTitle) || text(source?.rawTitle ?? source?.title);
  const rootRemark = text(initialNormalized.remark) || text(source?.remark);

  const visited = new Set();
  if (detailId !== undefined && isIdentifier(detailId)) {
    visited.add(visitKey('detail', { id: detailId }));
  }

  const mergedLines = [];
  const seenPanShares = new Map();
  const seenDirectSignatures = new Set();
  const lineIdOccurrences = new Map();

  function collectLines(lines, context) {
    for (const line of lines) {
      if (!Array.isArray(line.episodes) || line.episodes.length === 0) continue;
      const share = extractLineShare(line);
      if (share) {
        const shareKey = `${share.provider}:${share.shareId}`;
        const label = buildReadablePanLabel(line, share, context, rootTitle);
        const existingIndex = seenPanShares.get(shareKey);
        if (existingIndex !== undefined) {
          const existing = mergedLines[existingIndex];
          const existingShare = extractLineShare(existing);
          if (!existingShare?.password && share.password) {
            mergedLines[existingIndex] = { ...line, id: existing.id, label: existing.label || label };
          }
          continue;
        }
        const baseId = String(line.id);
        const occ = lineIdOccurrences.get(baseId) ?? 0;
        lineIdOccurrences.set(baseId, occ + 1);
        const id = occ === 0 ? line.id : `line:${identity([baseId, occ])}`;
        seenPanShares.set(shareKey, mergedLines.length);
        mergedLines.push({ ...line, id, label });
        continue;
      }
      const signature = `${String(line.flag ?? line.id)}\0${line.episodes.map(ep => String(ep.playId ?? ep.id)).join('\x1f')}`;
      if (seenDirectSignatures.has(signature)) continue;
      seenDirectSignatures.add(signature);
      const baseId = String(line.id);
      const occ = lineIdOccurrences.get(baseId) ?? 0;
      lineIdOccurrences.set(baseId, occ + 1);
      const id = occ === 0 ? line.id : `line:${identity([baseId, occ])}`;
      mergedLines.push({ ...line, id });
    }
  }

  collectLines(initialNormalized.lines, null);

  let currentLevel = initialNormalized.navigationItems
    .map((nav, index) => ({
      nav,
      priority: classifyGroupPriority(nav, panSettings),
      groupKey: `root:${index}`,
      parentContext: { name: nav.name, remark: nav.remark },
    }))
    .sort((a, b) => a.priority - b.priority);

  let expansions = 0;
  let categoryUnsupported = false;

  async function invokeNode(action, payload) {
    if (signal?.aborted) throw fail('CANCELLED');
    const key = visitKey(action, payload);
    if (visited.has(key)) return { skipped: true, raw: null };
    if (expansions >= MAX_TOTAL_EXPANSIONS) return { skipped: true, raw: null };
    visited.add(key);
    expansions++;
    try {
      const raw = await fetchAction(action, payload, signal);
      return { skipped: false, raw, errorCode: null };
    } catch (error) {
      if (signal?.aborted || FATAL_CODES.has(error?.code)) throw error;
      return { skipped: false, raw: null, errorCode: error?.code ?? 'UPSTREAM_ERROR' };
    }
  }

  for (let depth = 1; depth <= MAX_DEPTH && currentLevel.length > 0 && expansions < MAX_TOTAL_EXPANSIONS; depth++) {
    if (signal?.aborted) throw fail('CANCELLED');
    const orderedTasks = interleaveByGroup(currentLevel);
    const results = await runConcurrent(orderedTasks, CONCURRENCY, signal, async task => {
      const { nav } = task;
      const nodeSource = {
        ...source,
        detailId: nav.id !== undefined && isIdentifier(nav.id) ? nav.id : detailId,
        ...(rootTitle ? { rawTitle: rootTitle } : {}),
        ...(rootRemark ? { remark: rootRemark } : {}),
      };

      let normalized = null;
      if (nav.kind === 'navigation') {
        const res = await invokeNode(nav.action, nav.payload);
        if (!res.skipped && res.raw !== null && res.raw !== undefined) {
          try { normalized = normalizeDetail(res.raw, { source: nodeSource, panSettings }); } catch { normalized = null; }
        }
      } else if (nav.kind === 'folder') {
        let shouldFallback = categoryUnsupported;
        if (!categoryUnsupported) {
          const catPayload = { id: nav.id, page: 1, filter: true, filters: {} };
          const res = await invokeNode('category', catPayload);
          if (res.errorCode && CATEGORY_UNSUPPORTED_CODES.has(res.errorCode)) {
            categoryUnsupported = true;
            shouldFallback = true;
          } else if (!res.skipped && res.raw !== null && res.raw !== undefined) {
            try { normalized = normalizeDetail(res.raw, { source: nodeSource, panSettings }); } catch { normalized = null; }
            if (!normalized || (normalized.lines.length === 0 && normalized.navigationItems.length === 0)) {
              shouldFallback = true;
            }
          } else if (!res.skipped) {
            shouldFallback = true;
          }
        }
        if (shouldFallback) {
          const detailRes = await invokeNode('detail', { id: nav.id });
          if (!detailRes.skipped && detailRes.raw !== null && detailRes.raw !== undefined) {
            try { normalized = normalizeDetail(detailRes.raw, { source: nodeSource, panSettings }); } catch { normalized = null; }
          }
        }
      } else {
        const res = await invokeNode('detail', { id: nav.id });
        if (!res.skipped && res.raw !== null && res.raw !== undefined) {
          try { normalized = normalizeDetail(res.raw, { source: nodeSource, panSettings }); } catch { normalized = null; }
        }
      }
      return { task, normalized };
    });

    const nextLevel = [];
    for (const outcome of results) {
      if (!outcome?.normalized) continue;
      const { task, normalized } = outcome;
      const context = {
        name: text(task.nav.name) || text(task.parentContext?.name),
        remark: text(task.nav.remark) || text(task.parentContext?.remark),
      };
      collectLines(normalized.lines, context);
      if (depth < MAX_DEPTH && normalized.navigationItems.length > 0) {
        const cappedChildren = normalized.navigationItems.slice(0, MAX_CHILDREN_PER_GROUP);
        for (const child of cappedChildren) {
          const childPriority = task.priority === 0 ? classifyGroupPriority(child, panSettings) : task.priority;
          nextLevel.push({
            nav: child,
            priority: childPriority,
            groupKey: task.groupKey,
            parentContext: context,
          });
        }
      }
    }
    currentLevel = nextLevel;
  }

  return {
    ...(detailId === undefined ? {} : { vod_id: detailId, detailId }),
    ...(rootTitle ? { vod_name: rootTitle, title: rootTitle, rawTitle: rootTitle } : {}),
    ...(rootRemark ? { vod_remarks: rootRemark, remark: rootRemark } : {}),
    ...(initialNormalized.kind === undefined ? {} : { kind: initialNormalized.kind }),
    ...(initialNormalized.season === undefined ? {} : { season: initialNormalized.season }),
    lines: mergedLines,
  };
}
