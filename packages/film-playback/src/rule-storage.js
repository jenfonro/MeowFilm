import { readOwnerRevision } from '@meowfilm/storage/statements';

const columns = ['group_name', 'position', 'pattern', 'replacement', 'flags'];
const snapshot = [
  readOwnerRevision('film.rules'),
  { sql: 'SELECT group_name,row_revision,overridden FROM film_rule_groups', rows: true, maxRows: 5 },
  { sql: `SELECT ${columns.join(',')} FROM film_rules ORDER BY group_name,position`, rows: true },
];
const failure = code => Object.assign(new Error(code), { code });

function decode([owner, groups, entries], defaults, nativeOwner = false, expectedGroups = Object.keys(defaults)) {
  if (nativeOwner && (owner?.[0]?.revision ?? 0) === 0) return { rules: { ...defaults }, versions: new Map(), overridden: new Set() };
  const rules = { ...defaults }, versions = new Map(), overridden = new Set();
  for (const group of groups) {
    const key = group.group_name;
    if (!Object.hasOwn(defaults, key) || !Number.isSafeInteger(group.row_revision) || group.row_revision < 0)
      throw failure('CORRUPT_STORAGE');
    versions.set(key, group.row_revision);
    if (group.overridden) {
      overridden.add(key);
      rules[key] = [];
    }
  }
  if (versions.size !== expectedGroups.length) throw failure('CORRUPT_STORAGE');
  for (const row of entries) {
    const key = row.group_name;
    if (!overridden.has(key) || row.position !== rules[key].length) throw failure('CORRUPT_STORAGE');
    const match = key === 'episodeRules' || key === 'movieRules' || key === 'seasonRules';
    rules[key].push(match ? {
      pattern: row.pattern,
      ...(row.replacement === null ? {} : { replace: row.replacement }),
      ...(row.flags === null ? {} : { flags: row.flags }),
    } : row.pattern);
  }
  return { rules, versions, overridden };
}

/** Read-only projection of the native-owned shared rule groups. */
export function openRuleStorage(root, openDatabase) {
  const db = openDatabase(root);
  const translate = error => failure(error.code === 'STORAGE_CONFLICT' ? 'STORAGE_CHANGED' :
    ['CORRUPT_STORAGE', 'STORAGE_SCHEMA', 'STORAGE_CORRUPT'].includes(error.code) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
  return {
    async read(defaults) {
      try { return decode(await db.snapshot(snapshot), defaults, true); }
      catch (error) { throw translate(error); }
    },
    async readGroups(groups, currentRules, defaults) {
      try {
        const rows = await db.snapshot([
          readOwnerRevision('film.rules'),
          { sql: 'SELECT group_name,row_revision,overridden FROM film_rule_groups WHERE group_name IN (' + groups.map(() => '?').join(',') + ')', params: groups, rows: true },
          { sql: `SELECT ${columns.join(',')} FROM film_rules WHERE group_name IN (${groups.map(() => '?').join(',')}) ORDER BY group_name,position`, params: groups, rows: true },
        ]);
        const result = { rules: { ...currentRules }, versions: new Map(), overridden: new Set() };
        const decoded = decode(rows, defaults, true, groups);
        for (const group of groups) {
          result.rules[group] = decoded.rules[group];
          result.versions.set(group, decoded.versions.get(group));
          if (decoded.overridden.has(group)) result.overridden.add(group);
        }
        return result;
      }
      catch (error) { throw translate(error); }
    },
    close: () => db.close(),
  };
}
