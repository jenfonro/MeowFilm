import { checkSource, identity, object, requireValue, sourceIdentity, text } from './identity.js';
import { readOwnerRevision } from '@meowfilm/storage/statements';

function accountFingerprint(instance) {
  const saved = (instance.accountSync ?? []).filter(row => row.status === 'saved')
    .map(({ provider, revision }) => [provider, revision ?? null])
    .sort(([a], [b]) => a.localeCompare(b));
  return identity(saved);
}

/**
 * Self-contained live source & pan-alias resolver inside the Node film owner.
 * Combines `film.video-sources` + `cat.sources` native settings with live
 * `cat` runtime instances so clients never pass installationId/generation/sources.
 */
export function createFilmSourceRegistry({ providerPorts, dataRoot, openDatabase } = {}) {
  requireValue(object(providerPorts));
  const db = openDatabase(dataRoot);
  let videoSources = null;
  let deletedSources = new Set();
  let catEnabled = new Map();
  let panMappings = [];
  let panProviders = { baidu: true, quark: true, uc: true, tianyi: true, yidong: true };
  async function reloadVideoSources() {
    const [videoRevision, catRevision, scripts, rows, deletions] = await db.snapshot([
      readOwnerRevision('film.video-sources'), readOwnerRevision('cat.sources'),
      { sql: 'SELECT installation_id,enabled FROM cat_scripts', rows: true },
      { sql: 'SELECT installation_id,site_key,name,enabled,home_visible,search_enabled,aggregate_images,sort_order,position FROM film_video_sources ORDER BY sort_order ASC, position ASC, installation_id ASC, site_key ASC', rows: true },
      { sql: 'SELECT installation_id,site_key FROM film_source_deletions', rows: true },
    ]);
    catEnabled = new Map((catRevision?.[0]?.revision ?? 0) > 0 ? scripts.map(row => [row.installation_id, row.enabled === 1]) : []);
    const hasVideoConfig = (videoRevision?.[0]?.revision ?? 0) > 0;
    videoSources = !hasVideoConfig ? null : rows.map(row => ({
      installationId: row.installation_id, siteKey: row.site_key, name: row.name, enabled: row.enabled === 1,
      homeVisible: row.home_visible === 1, searchEnabled: row.search_enabled === 1,
      aggregateImages: row.aggregate_images === 1, sortOrder: row.sort_order, position: row.position,
    }));
    deletedSources = !hasVideoConfig ? new Set() : new Set(deletions
      .filter(row => text(row.installation_id) && text(row.site_key))
      .map(row => sourceIdentity({ engine: 'cat', installationId: row.installation_id, siteId: row.site_key })));
  }
  async function reloadCatRouting() {
    const [revision, scripts, providers, mappings, aliases] = await db.snapshot([
      readOwnerRevision('cat.sources'),
      { sql: 'SELECT installation_id,enabled FROM cat_scripts', rows: true },
      { sql: 'SELECT provider,enabled FROM cat_providers', rows: true },
      { sql: 'SELECT position,provider FROM cat_mappings ORDER BY position', rows: true },
      { sql: 'SELECT mapping_position,alias FROM cat_mapping_aliases ORDER BY mapping_position,position', rows: true },
    ]);
    catEnabled = new Map((revision?.[0]?.revision ?? 0) > 0 ? scripts.map(row => [row.installation_id, row.enabled === 1]) : []);
    panProviders = { baidu: true, quark: true, uc: true, tianyi: true, yidong: true };
    if ((revision?.[0]?.revision ?? 0) > 0) for (const row of providers) panProviders[row.provider] = row.enabled === 1;
    const grouped = new Map();
    if ((revision?.[0]?.revision ?? 0) > 0) for (const mapping of mappings) {
      grouped.set(mapping.provider, aliases.filter(row => row.mapping_position === mapping.position).map(row => row.alias));
    }
    panMappings = [...grouped].map(([provider, values]) => ({ provider, aliases: values }));
  }
  const ready = Promise.all([reloadVideoSources(), reloadCatRouting()]);
  const close = () => db.close();

  function panMappingsInfo() {
    const mappings = panMappings;
    return { mappings, revision: identity('pan-mappings', mappings) };
  }

  async function panInterceptionInfo() {
    return { providers: panProviders, revision: identity('pan-interception', panProviders) };
  }

  async function catRoutingInfo({ signal } = {}) {
    const port = providerPorts.cat;
    if (!port) return { providers: {}, mappings: {}, revision: 'unavailable' };
    await port.ready();
    const reply = await port.status({}, { signal });
    if (reply?.ok !== true) return { providers: {}, mappings: {}, revision: 'unavailable' };
    return reply.value?.routing ?? { providers: {}, mappings: {}, revision: 'unavailable' };
  }

  async function readProviderInstances(engine, signal) {
    const port = providerPorts[engine];
    if (!port) return [];
    await port.ready();
    const reply = await port.status({}, { signal });
    if (reply?.ok !== true || !Array.isArray(reply.value?.instances)) return [];
    return reply.value.instances;
  }

  async function liveSourcesState({ signal } = {}) {
    const configured = videoSources;
    const catInstances = await readProviderInstances('cat', signal);

    const pending = catInstances.some(inst => {
      if (inst?.state !== 'starting') return false;
      const instEnabled = catEnabled.size > 0
        ? catEnabled.get(inst.installationId) === true
        : inst.enabled !== false;
      if (!instEnabled) return false;
      if (configured !== null) {
        const instRows = configured.filter(row => object(row) && row.installationId === inst.installationId);
        return instRows.length === 0 || instRows.some(row => row.enabled !== false);
      }
      return true;
    });

    const resolved = [];
    if (configured !== null) {
      const catByInstall = new Map(
        catInstances
          .filter(inst => inst?.state === 'ready' && Number.isSafeInteger(inst.generation) && inst.generation > 0)
          .map(inst => [inst.installationId, inst]),
      );
      const ordered = [...configured].sort((a, b) =>
        (Number(a.sortOrder ?? 0) - Number(b.sortOrder ?? 0)) ||
        (Number(a.position ?? 0) - Number(b.position ?? 0)) ||
        String(a.installationId ?? '').localeCompare(String(b.installationId ?? '')) ||
        String(a.siteKey ?? '').localeCompare(String(b.siteKey ?? '')));
      const seenKeys = new Set();
      for (const row of ordered) {
        if (!object(row) || !text(row.installationId) || !text(row.siteKey)) continue;
        if (catEnabled && catEnabled.get(row.installationId) !== true) continue;
        const inst = catByInstall.get(row.installationId);
        const site = inst?.sites?.find(item => item?.key === row.siteKey);
        if (!inst || !site) continue;
        const siteHasSearch = Array.isArray(site.actions) ? site.actions.includes('search') : site.searchable !== false;
        const source = checkSource({
          engine: 'cat',
          installationId: row.installationId,
          siteId: row.siteKey,
          generation: inst.generation,
          sourceHash: inst.sourceHash,
          accountFingerprint: accountFingerprint(inst),
          name: text(row.name) || text(site.name) || row.siteKey,
          enabled: row.enabled !== false,
          searchable: row.searchEnabled !== false && siteHasSearch,
          aggregateImages: row.aggregateImages === true,
          order: resolved.length,
        });
        if (seenKeys.has(source.key)) continue;
        seenKeys.add(source.key);
        resolved.push(source);
      }
      for (const inst of catInstances) {
        if (inst?.state !== 'ready' || !Number.isSafeInteger(inst.generation) || inst.generation <= 0) continue;
        const instEnabled = catEnabled.size > 0
          ? catEnabled.get(inst.installationId) === true
          : inst.enabled !== false;
        if (!instEnabled) continue;
        for (const site of inst.sites ?? []) {
          if (!text(site?.key)) continue;
          const key = sourceIdentity({ engine: 'cat', installationId: inst.installationId, siteId: site.key });
          if (seenKeys.has(key) || deletedSources.has(key)) continue;
          const siteHasSearch = Array.isArray(site.actions) ? site.actions.includes('search') : site.searchable !== false;
          const source = checkSource({
            engine: 'cat',
            installationId: inst.installationId,
            siteId: site.key,
            generation: inst.generation,
            sourceHash: inst.sourceHash,
            accountFingerprint: accountFingerprint(inst),
            name: text(site.name) || site.key,
            enabled: true,
            searchable: siteHasSearch,
            aggregateImages: false,
            order: resolved.length,
          });
          seenKeys.add(source.key);
          resolved.push(source);
        }
      }
    } else {
      // Uninitialized `film.video-sources` uses live defaults.
      for (const inst of catInstances) {
        if (inst?.state !== 'ready' || !Number.isSafeInteger(inst.generation) || inst.generation <= 0) continue;
        if (catEnabled && catEnabled.get(inst.installationId) === false) continue;
        for (const site of inst.sites ?? []) {
          if (!text(site?.key)) continue;
          const siteHasSearch = Array.isArray(site.actions) ? site.actions.includes('search') : site.searchable !== false;
          resolved.push(checkSource({
            engine: 'cat',
            installationId: inst.installationId,
            siteId: site.key,
            generation: inst.generation,
            sourceHash: inst.sourceHash,
            accountFingerprint: accountFingerprint(inst),
            name: text(site.name) || site.key,
            enabled: true,
            searchable: siteHasSearch,
            aggregateImages: false,
            order: resolved.length,
          }));
        }
      }
    }
    return { sources: resolved, pending };
  }

  async function liveSources(options) {
    return (await liveSourcesState(options)).sources;
  }

  async function historySourceNames(requestedKeys) {
    const needed = new Set(requestedKeys ?? []);
    if (needed.size === 0) return new Map();
    const instanceSites = new Map();
    if (videoSources === null || [...needed].some(key => !videoSources.some(row => {
      const rowKey = text(row?.installationId) && text(row?.siteKey)
        ? sourceIdentity({ engine: 'cat', installationId: row.installationId, siteId: row.siteKey }) : '';
      return rowKey === key && Boolean(text(row.name));
    }))) {
      const instances = await readProviderInstances('cat');
      for (const instance of instances) {
        for (const site of instance?.sites ?? []) {
          const installationId = text(instance?.installationId), siteId = text(site?.key);
          if (!installationId || !siteId) continue;
          const key = sourceIdentity({ engine: 'cat', installationId, siteId });
          const siteName = text(site?.name);
          if (needed.has(key) && siteName) instanceSites.set(key, siteName);
        }
      }
    }
    const names = new Map();
    if (videoSources !== null) {
      for (const row of videoSources) {
        const installationId = text(row?.installationId), siteId = text(row?.siteKey);
        if (!installationId || !siteId) continue;
        const key = sourceIdentity({ engine: 'cat', installationId, siteId });
        if (!needed.has(key)) continue;
        const name = text(row.name) || instanceSites.get(key) || '';
        if (name) names.set(key, name);
      }
    } else {
      for (const [key, name] of instanceSites) if (needed.has(key) && name) names.set(key, name);
    }
    const missing = [...needed].filter(key => !names.has(key));
    if (missing.length) {
      const rows = await db.query('SELECT installation_id,site_key,site_name FROM cat_installation_sites', []);
      for (const row of rows) {
        const key = sourceIdentity({ engine: 'cat', installationId: row.installation_id, siteId: row.site_key });
        const name = text(row.site_name);
        if (needed.has(key) && name && !names.has(key)) names.set(key, name);
      }
    }
    return names;
  }

  async function catalogSources({ signal } = {}) {
    const live = await liveSources({ signal });
    const [configured, sites] = await db.snapshot([
      { sql: 'SELECT installation_id,site_key,name,enabled,search_enabled,position,sort_order FROM film_video_sources ORDER BY sort_order,position,installation_id,site_key', rows: true },
      { sql: 'SELECT installation_id,site_key,site_name,position FROM cat_installation_sites ORDER BY installation_id,position,site_key', rows: true },
    ]);
    const byKey = new Map();
    for (const row of configured) {
      const sourceKey = sourceIdentity({ engine: 'cat', installationId: row.installation_id, siteId: row.site_key });
      if (deletedSources.has(sourceKey)) continue;
      byKey.set(sourceKey, { sourceKey, installationId: row.installation_id, siteId: row.site_key,
        name: text(row.name), enabled: row.enabled === 1, searchable: row.search_enabled === 1, live: false,
        order: Number(row.sort_order) * 100000 + Number(row.position) });
    }
    for (const row of sites) {
      const sourceKey = sourceIdentity({ engine: 'cat', installationId: row.installation_id, siteId: row.site_key });
      if (deletedSources.has(sourceKey)) continue;
      if (!byKey.has(sourceKey)) byKey.set(sourceKey, { sourceKey, installationId: row.installation_id,
        siteId: row.site_key, name: text(row.site_name), enabled: false, searchable: false, live: false,
        order: 100000000 + Number(row.position) });
    }
    for (const source of live) {
      const item = byKey.get(source.key) ?? { sourceKey: source.key, installationId: source.installationId,
        siteId: source.siteId, name: source.name, enabled: source.enabled !== false,
        searchable: source.searchable === true, live: false, order: 200000000 + source.order };
      item.name ||= source.name;
      item.enabled = source.enabled !== false;
      item.searchable = source.searchable === true;
      item.live = true;
      byKey.set(source.key, item);
    }
    return [...byKey.values()].sort((a, b) => a.order - b.order || a.sourceKey.localeCompare(b.sourceKey))
      .map(({ order, ...item }) => item);
  }

  return {
    ready, close, reloadVideoSources, reloadCatRouting,
    liveSources,
    liveSourcesState,
    historySourceNames,
    catalogSources,
    panMappingsInfo,
    panInterceptionInfo,
    catRoutingInfo,
  };
}
