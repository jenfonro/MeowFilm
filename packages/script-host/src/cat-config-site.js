const STRONG_SLUGS = new Set([
  'baseset', 'base_set', 'base-set', 'wexconfig', 'wex_config', 'wex-config',
  'configcenter', 'config_center', 'config-center', 'siteconfig', 'site_config', 'site-config',
]);
const GENERIC_SLUGS = new Set(['config', 'setting', 'settings', 'website']);

export function isCatConfigSite(site) {
  const key = typeof site?.key === 'string' ? site.key : '';
  const api = typeof site?.api === 'string' ? site.api : '';
  const actions = Array.isArray(site?.actions) ? site.actions : [];
  let path = api.trim().split(/[?#]/, 1)[0];
  if (/^https?:\/\//i.test(path)) {
    try { path = new URL(path).pathname; }
    catch { path = ''; }
  }
  const segments = path.split('/').filter(Boolean).map(segment => segment.toLowerCase());
  const apiSlug = segments.length >= 2 && ['spider', 'api'].includes(segments[0])
    ? segments[1]
    : segments.length === 1 || (segments.length === 2 && /^[0-9]+$/.test(segments[1]))
      ? segments[0] : '';
  let keySlug = key.trim().toLowerCase();
  keySlug = keySlug.replace(/^(?:nodejs|node|cat|catvod|csp|js|py|spider)[_-]+/, '');
  if (STRONG_SLUGS.has(apiSlug) || STRONG_SLUGS.has(keySlug)) return true;
  return (GENERIC_SLUGS.has(apiSlug) || GENERIC_SLUGS.has(keySlug)) &&
    !actions.includes('play') && !actions.includes('search');
}
