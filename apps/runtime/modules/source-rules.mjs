import { novelRuleSource } from '@meowfilm/novel-rules';
import { NativeJsonProgram } from '@meowfilm/script-host/native-json';
import { cloneJSONValue } from '@meowfilm/runtime-bridge/json';

const fault = code => Object.assign(new Error(code), { code });
const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const requests = {
  identity: ['book'],
  merge: ['books'],
  sourceCandidates: ['books', 'target'],
  matchChapter: ['chapters', 'anchor'],
  transform: ['title', 'blocks', 'book', 'source', 'rules', 'conversion'],
  cleanSearch: ['text', 'rules'],
  searchDisplay: ['query', 'books', 'sources', 'cleanRules', 'rawMode', 'previousPosters'],
  matchUrl: ['pattern', 'url'],
};
const nativeCodes = {
  INVALID_ARGUMENT: 'INVALID_REQUEST',
  TIMEOUT: 'TIMEOUT',
  CANCELLED: 'CANCELLED',
  STALE_SESSION: 'CLOSED',
  RESOURCE_LIMIT: 'LIMIT',
  NATIVE_ARTIFACT_INVALID: 'CAPABILITY_UNAVAILABLE',
  NATIVE_ABI_MISMATCH: 'CAPABILITY_UNAVAILABLE',
};

/** Pure computation only. Rule configuration and chapter publication stay native-owned. */
export function createSourceRules({ debug = null } = {}) {
  const interactiveProgram = new NativeJsonProgram(novelRuleSource, {
    allowDeadlineControl: true,
    debug,
    name: 'novel-rules:interactive',
  });
  const transformProgram = new NativeJsonProgram(novelRuleSource, {
    allowDeadlineControl: true,
    debug,
    name: 'novel-rules:transform',
  });
  const jobs = new Set();
  let closed = false, closing;
  function open(signal) {
    if (closed) throw fault('CLOSED');
    if (signal?.aborted) throw fault('CANCELLED');
  }
  async function invoke(request, signal, timeoutMs = 3_000) {
    open(signal);
    const target = request.operation === 'transform' ? transformProgram : interactiveProgram;
    try {
      const result = await target.invoke(request, { signal, timeoutMs });
      open(signal);
      return result;
    } catch (error) {
      if (closed) throw fault('CLOSED');
      if (signal?.aborted) throw fault('CANCELLED');
      throw fault(nativeCodes[error?.code] ?? 'SOURCE_FAILURE');
    }
  }
  async function process(request, signal) {
    const ruleKey = request.operation === 'searchDisplay' ? 'cleanRules' : 'rules';
    if (!['transform', 'cleanSearch', 'searchDisplay'].includes(request.operation)) {
      return invoke(request, signal, request.operation === 'matchUrl' ? 2_000 : 3_000);
    }
    const rules = request[ruleKey];
    if (!Array.isArray(rules)) throw fault('INVALID_REQUEST');
    let totalBudget = 3_000;
    for (const rule of rules) {
      if (!object(rule) || rule.isEnabled === false) continue;
      const raw = rule.timeoutMillisecond ?? rule.timeoutMs;
      totalBudget += Number.isSafeInteger(raw) && raw > 0 ? Math.min(raw, 3_000) : 3_000;
    }
    // Single cross-thread call: novel-rules tightens each step via __meowRunWithDeadline.
    return invoke(request, signal, Math.min(300_000, totalBudget));
  }
  return {
    async process(request, { signal } = {}) {
      open(signal);
      if (!object(request) || typeof request.operation !== 'string' ||
          !Object.hasOwn(requests, request.operation)) throw fault('INVALID_REQUEST');
      const captured = { operation: request.operation, ...Object.fromEntries(requests[request.operation]
        .filter(key => Object.hasOwn(request, key)).map(key => [key, cloneJSONValue(request[key])])) };
      const work = process(captured, signal);
      jobs.add(work);
      try { return await work; }
      finally { jobs.delete(work); }
    },
    diagnostics() {
      const interactive = interactiveProgram.stats();
      const transform = transformProgram.stats();
      return {
        closed,
        activeJobs: jobs.size,
        program: {
          name: 'novel-rules',
          live: interactive.live || transform.live,
          liveCount: Number(interactive.live) + Number(transform.live),
          queued: interactive.queued + transform.queued,
          running: interactive.running || transform.running,
          lanes: { interactive, transform },
        },
      };
    },
    close() {
      if (!closing) {
        closed = true;
        closing = (async () => {
          await Promise.all([interactiveProgram.close(), transformProgram.close()]);
          await Promise.allSettled([...jobs]);
        })();
      }
      return closing;
    },
  };
}
