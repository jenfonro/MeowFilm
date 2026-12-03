import { createHash } from 'node:crypto';
import { stringifyJSONValue, isRawJSON } from '@meowfilm/runtime-bridge/json';

export const metadataFailure = code => Object.assign(new Error(code), { code });
export const object = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const defaults = {
  tmdb: { apiBase: 'https://api.themoviedb.org/3', imageBase: 'https://image.tmdb.org',
    apiKey: '', accessToken: '', language: 'zh-CN', region: 'CN', includeAdult: false },
  douban: { apiBase: 'https://m.douban.com', searchBase: 'https://search.douban.com',
    imageBase: 'https://img3.doubanio.com', apiProxy: '', imageProxy: '', cookie: '' },
};
const columns = {
  tmdb: ['api_base', 'image_base', 'api_key', 'access_token', 'language', 'region', 'include_adult'],
  douban: ['api_base', 'search_base', 'image_base', 'api_proxy', 'image_proxy', 'cookie'],
};

/** Native settings are a projection, not a second writable fact source. */
export function createMetadataSettings(dataRoot, id, nativeSettings, openDatabase) {
  if (!Object.hasOwn(defaults, id)) throw metadataFailure('INVALID_REQUEST');
  const database = nativeSettings ? null : openDatabase(dataRoot), keys = Object.keys(defaults[id]);
  const table = `${id}_settings`;
  let snapshot, rowRevision = 0, dirty = true, activeRead, tail = Promise.resolve();
  const resettableBases = id === 'tmdb' ? ['apiBase', 'imageBase'] : ['apiBase', 'searchBase', 'imageBase'];
  const isCorruptError = error => ['STORAGE_CORRUPT', 'STORAGE_SCHEMA', 'CORRUPT_STORAGE'].includes(error?.code);
  const revision = value => createHash('sha256').update(stringifyJSONValue([id,
    keys.map(key => [key, value[key]])])).digest('hex');
  const visible = value => ({...value, revision:revision(value)});
  function read() {
    if (!dirty && snapshot) return snapshot;
    if (activeRead) return activeRead;
    const task = Promise.resolve().then(async () => { try {
      let nextSnapshot, nextRowRevision = rowRevision;
      if (nativeSettings) {
        const document = nativeSettings.read(id);
        if (document !== null && (!object(document) || document.version !== 1 ||
            !object(document.settings) || isRawJSON(document.settings))) throw metadataFailure('CORRUPT_STORAGE');
        nextSnapshot = {...defaults[id]};
        if (document !== null) {
          for (const key of keys) {
            if (!Object.hasOwn(document.settings, key)) continue;
            const value = document.settings[key];
            if (key === 'includeAdult' ? typeof value !== 'boolean' : typeof value !== 'string')
              throw metadataFailure('CORRUPT_STORAGE');
            nextSnapshot[key] = resettableBases.includes(key) && value === '' ? defaults[id][key] : value;
          }
        }
      } else {
        const [row] = await database.query(`SELECT ${columns[id].join(',')},row_revision FROM ${table} WHERE singleton=1`);
        nextRowRevision = row?.row_revision ?? 0;
        nextSnapshot = row ? Object.fromEntries(keys.map((key,index) => {
          const raw = row[columns[id][index]];
          return [key, key === 'includeAdult' ? Boolean(raw)
            : resettableBases.includes(key) && raw === '' ? defaults[id][key] : raw];
        })) : {...defaults[id]};
      }
      if (activeRead === task) {
        rowRevision = nextRowRevision;
        snapshot = nextSnapshot;
        dirty = false;
      }
      return nextSnapshot;
    } catch (error) {
      throw metadataFailure(isCorruptError(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
    } finally { if (activeRead === task) activeRead = undefined; } });
    activeRead = task;
    return task;
  }
  const ready = read(); ready.catch(() => {});
  let disposal;
  return {
    ready, read,
    invalidate() { activeRead = undefined; dirty = true; },
    async get() { return visible(await read()); },
    update(patch) {
      const work = tail.then(async () => {
        if (nativeSettings) throw metadataFailure('PERMISSION_DENIED');
        if (!object(patch) || isRawJSON(patch))
          throw metadataFailure('INVALID_REQUEST');
        const current = await read(), value = {...current};
        for (const key of keys) if (Object.hasOwn(patch,key)) {
          if (key === 'includeAdult' ? typeof patch[key] !== 'boolean' : typeof patch[key] !== 'string')
            throw metadataFailure('INVALID_REQUEST');
          value[key] = resettableBases.includes(key) && patch[key] === ''
            ? defaults[id][key] : patch[key];
        }
        if (keys.every(key => current[key] === value[key])) return visible(current);
        const values = keys.map(key => key === 'includeAdult' ? Number(value[key]) : value[key]);
        try {
          if (rowRevision) await database.execute(`UPDATE ${table} SET ${columns[id].map(key => key+'=?').join(',')},` +
            'row_revision=row_revision+1 WHERE singleton=1 AND row_revision=?', [...values,rowRevision], {expectChanges:1});
          else await database.execute(`INSERT INTO ${table}(singleton,${columns[id].join(',')},row_revision) VALUES(1,` +
            values.map(() => '?').join(',') + ',1) ON CONFLICT(singleton) DO NOTHING', values, {expectChanges:1});
        } catch (error) {
          activeRead = undefined;
          dirty = true;
          throw metadataFailure(error?.code === 'STORAGE_CONFLICT' ? 'STORAGE_CONFLICT'
            : isCorruptError(error) ? 'CORRUPT_STORAGE' : 'STORAGE_ERROR');
        }
        activeRead = undefined; ++rowRevision; snapshot = value; dirty = false;
        return visible(value);
      });
      tail = work.catch(() => {});
      return work;
    },
    close() { return disposal ??= (async () => { await Promise.allSettled([ready,tail]); await database?.close(); })(); },
  };
}
