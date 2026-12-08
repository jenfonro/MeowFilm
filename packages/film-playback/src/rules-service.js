import { openRuleStorage } from './rule-storage.js';
import { createHash } from 'node:crypto';
import { isAbsolute } from 'node:path';
import { cloneJSONValue, stringifyJSONValue } from '@meowfilm/runtime-bridge/json';
import { NativeJsonProgram } from '@meowfilm/script-host/native-json';
import { bindRuleSnapshot, filmRuleFailure, filmRuleKernelRevision, filmRuleSource, validRuleText } from './rules.js';
import { freeze } from './identity.js';

const fault = code => Object.assign(new Error(code), { code });
const digest = value => createHash('sha256').update(value).digest('hex');
const ruleGroups = {
  episodeClean: ['episodeCleanRegexRules', 'episode'],
  episode: ['episodeRules', 'episode'],
  movie: ['movieRules', 'movie'],
  search: ['aggregateRegexRules', 'search'],
  season: ['seasonRules', 'season'],
};
function groupInfo(group) {
  if (typeof group !== 'string' || !Object.hasOwn(ruleGroups, group)) throw fault('INVALID_REQUEST');
  return ruleGroups[group];
}
function previewRequest({ section, text, query }) {
  if (!['episode', 'movie', 'search', 'season'].includes(section) || !validRuleText(text) ||
      section === 'search' && query !== undefined && !validRuleText(query)) throw fault('INVALID_REQUEST');
  return { section, text, ...(section === 'search' && query !== undefined ? { query } : {}) };
}

/** Read native-owned rules and execute previews without persisting drafts. */
export function createFilmRulesService({ dataRoot, openDatabase, debug = null } = {}) {
  if (typeof dataRoot !== 'string' || !isAbsolute(dataRoot) || dataRoot.includes('\0') ||
      dataRoot.split(/[\\/]/).includes('..')) throw fault('INVALID_REQUEST');
  const storage = openRuleStorage(dataRoot, openDatabase);
  const program = new NativeJsonProgram(filmRuleSource, { debug, name: 'film-rules' }), jobs = new Set();
  let closed = false, closing, initialized, committed, defaults, basis;
  function open(signal) {
    if (closed) throw fault('CLOSED');
    if (signal?.aborted) throw fault('CANCELLED');
  }
  function tracked(work) {
    jobs.add(work);
    void work.finally(() => jobs.delete(work)).catch(() => {});
    return work;
  }
  async function snapshotOf(rawRules) {
    const { rules } = await invokeNative({ operation: 'save', rules: rawRules });
    const snapshot = freeze({ rules, revision: digest(stringifyJSONValue([filmRuleKernelRevision(), rules])) });
    return bindRuleSnapshot(snapshot, (request, options) => invokeNative(request, options));
  }
  function invokeNative(request, { signal } = {}) {
    open(signal);
    return tracked(program.invoke(request, { signal }).catch(error => { throw filmRuleFailure(error); }));
  }
  function initialize() {
    return initialized ??= tracked((async () => {
      defaults ??= (await invokeNative({ operation: 'defaults' })).rules;
      open();
      basis = await storage.read(defaults);
      committed = await snapshotOf(basis.rules);
    })().catch(error => {
      initialized = undefined;
      throw error;
    }));
  }
  async function snapshot() {
    open();
    await initialize();
    open();
    return committed;
  }
  return {
    get: snapshot, snapshot,
    async previewGroup({ group, rules, request }, { signal } = {}) {
      const [key, section] = groupInfo(group);
      const draft = cloneJSONValue(rules);
      request = previewRequest(request);
      if (request.section !== section) throw fault('INVALID_REQUEST');
      open(signal);
      const saved = (await snapshot()).rules;
      open(signal);
      return invokeNative({ operation: 'preview', request,
        rules: { ...saved, [key]: draft } }, { signal });
    },
    async preview({ request, rules }, { signal } = {}) {
      open(signal);
      request = previewRequest(request);
      let selected;
      if (rules === undefined) {
        selected = (await snapshot()).rules;
        open(signal);
      } else selected = rules;
      return invokeNative({ operation: 'preview', request, rules: selected }, { signal });
    },
    async settingsChanged(change) {
      await initialize();
      const groups = change?.groups;
      basis = groups?.length ? await storage.readGroups(groups, basis.rules, defaults)
        : await storage.read(defaults);
      open();
      committed = await snapshotOf(basis.rules);
    },

    diagnostics() {
      return {
        closed,
        activeJobs: jobs.size,
        program: program.stats(),
      };
    },
    close() {
      if (!closing) {
        closed = true;
        closing = (async () => {
          await program.close();
          await Promise.allSettled([...jobs]);
          await storage?.close();
        })();
      }
      return closing;
    },
  };
}
