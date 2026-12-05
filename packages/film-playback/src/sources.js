import { checkSource, fail, identity, object, requireValue, sourceIdentity, text } from './identity.js';
import { readOwnerRevision } from '@meowfilm/storage/statements';

/**
 * Self-contained live source & pan-alias resolver inside the Node film owner.
 * Combines `film.video-sources` + `cat.sources` native settings with live
 * `cat` / `source` runtime instances so clients never pass installationId/generation/sources.
 */
export function createFilmSourceRegistry({ providerPorts, dataRoot, openDatabase, configurationOwner = 'runtime' } = {}) {
  requireValue(object(providerPorts));
  const native = configurationOwner === 'native';
  const db = native ? openDatabase(dataRoot) : null;
  let videoSources = null;
  let catEnabled = native ? new Map() : null;
  let panMappings = [];
  let panProviders = { baidu: true, quark: true, uc: true, tianyi: true, yidong: true };
  async function reloadVideoSources() {
    if (!native) return;
    const [videoRevision, catRevision, scripts, rows] = await db.snapshot([
      readOwnerRevision('film.video-sources'), readOwnerRevision('cat.sources'),
      { sql: 'SELECT installation_id,enabled FROM cat_scripts', rows: true },
      { sql: 'SELECT installation_id,site_key,name,enabled,home_visible,search_enabled,aggregate_images,sort_order,position FROM film_video_sources ORDER BY sort_order ASC, position ASC, installation_id ASC, site_key ASC', rows: true },
    ]);
    catEnabled = new Map((catRevision?.[0]?.revision ?? 0) > 0 ? scripts.map(row => [row.installation_id, row.enabled === 1]) : []);
    videoSources = (videoRevision?.[0]?.revision ?? 0) === 0 ? null : rows.map(row => ({
      installationId: row.installation_id, siteKey: row.site_key, name: row.name, enabled: row.enabled === 1,
      homeVisible: row.home_visible === 1, searchEnabled: row.search_enabled === 1,
      aggregateImages: row.aggregate_images === 1, sortOrder: row.sort_order, position: row.position,
    }));
  }
  async function reloadCatRouting() {
    if (!native) return;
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
  const ready = native ? Promise.all([reloadVideoSources(), reloadCatRouting()]) : Promise.resolve();
  const close = native ? () => db.close() : async () => {};

  function panMappingsInfo() {
    const mappings = panMappings;
    return { mappings, revision: identity('pan-mappings', mappings) };
  }

  async function panInterceptionInfo() {
    if (!native) return catRoutingInfo();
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

  async function liveSources({ explicitSources, signal } = {}) {
    if (Array.isArray(explicitSources)) {
      return explicitSources.map((src, order) => ({ ...checkSource(src), order: src.order ?? order }));
    }
    const configured = videoSources;
    const [catInstances, sourceInstances] = await Promise.all([
      readProviderInstances('cat', signal),
      readProviderInstances('source', signal),
    ]);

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
      const resolved = [];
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
          name: text(row.name) || text(site.name) || row.siteKey,
          enabled: row.enabled !== false,
          searchable: row.searchEnabled !== false && siteHasSearch,
          smartSkip: row.smartSkip === true,
          aggregateImages: row.aggregateImages === true,
          order: resolved.length,
        });
        if (seenKeys.has(source.key)) continue;
        seenKeys.add(source.key);
        resolved.push(source);
      }
      return resolved;
    }

    // Uninitialized `film.video-sources` (revision === 0) or configurationOwner === 'runtime':
    // enumerate ready enabled instances directly using default options.
    const resolved = [];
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
          name: text(site.name) || site.key,
          enabled: true,
          searchable: siteHasSearch,
          aggregateImages: false,
          order: resolved.length,
        }));
      }
    }
    for (const inst of sourceInstances) {
      if (inst?.state !== 'ready' || inst.protocol !== 'cat' ||
          !Number.isSafeInteger(inst.generation) || inst.generation <= 0 ||
          !Number.isSafeInteger(inst.revision) || inst.revision <= 0) continue;
      resolved.push(checkSource({
        engine: 'source',
        installationId: inst.installationId,
        siteId: 'source',
        generation: inst.generation,
        revision: inst.revision,
        name: text(inst.name) || inst.installationId,
        enabled: true,
        searchable: true,
        aggregateImages: false,
        order: resolved.length,
      }));
    }
    return resolved;
  }

  async function resolveSingleSource(input, { signal } = {}) {
    requireValue(object(input));
    if (Number.isSafeInteger(input.generation) && input.generation > 0 && text(input.installationId) && text(input.siteId)) {
      return checkSource(input);
    }
    const installationId = text(input.installationId);
    const siteId = text(input.siteKey ?? input.siteId);
    const key = text(input.key ?? input.sourceKey);
    const all = await liveSources({ signal });
    const matched = all.find(src =>
      (key && src.key === key) ||
      (installationId && siteId && src.installationId === installationId && src.siteId === siteId));
    if (matched) return matched;
    if (installationId && siteId) {
      const catInstances = await readProviderInstances('cat', signal);
      const inst = catInstances.find(row => row?.installationId === installationId &&
        row.state === 'ready' && Number.isSafeInteger(row.generation) && row.generation > 0);
      const site = inst?.sites?.find(row => row?.key === siteId);
      requireValue(inst && site, 'SOURCE_NOT_FOUND');
      return checkSource({
        engine: 'cat',
        installationId,
        siteId,
        generation: inst.generation,
        key: sourceIdentity({ engine: 'cat', installationId, siteId }),
        name: text(input.name) || text(site.name) || siteId,
        enabled: true,
        searchable: true,
      });
    }
    throw fail('SOURCE_NOT_FOUND');
  }

  return {
    ready, close, reloadVideoSources, reloadCatRouting,
    liveSources,
    resolveSingleSource,
    panMappingsInfo,
    panInterceptionInfo,
    catRoutingInfo,
  };
}
