import { createAppRuntime, closeModulesInOrder } from './bootstrap.mjs';
import { createMusicScriptModule } from './modules/music-script.mjs';
import { createCatScriptModule } from './modules/cat-script.mjs';
import { createSourceRuntimeModule } from './modules/source-runtime.mjs';
import { createPanRuntimeModule } from './modules/pan-runtime.mjs';
import { createTMDBDataModule, createDoubanDataModule } from './modules/metadata-data.mjs';
import { createFilmPlaybackModule } from './modules/film-playback.mjs';
import { createMusicPlatformModule } from './modules/music-platform.mjs';
import { createNeteaseTokenModule } from './modules/netease-token.mjs';

export { createAppRuntime } from './bootstrap.mjs';

/** Shared nine-module App assembly used by both iOS and Windows aggregate entries. */
export async function assembleAppModules({
  dataRoot,
  configurationOwner = 'runtime',
  sourceConfigurationOwner = configurationOwner,
  debug = null,
  platform,
  openDatabase,
  onStage,
}) {
  if (!['runtime', 'native'].includes(configurationOwner) || !['runtime', 'native'].includes(sourceConfigurationOwner)) throw new TypeError('Invalid configuration owner');
  if (typeof openDatabase !== 'function') throw new TypeError('openDatabase must be a function');
  const created = [];
  const own = module => (created.push(module), module);
  let stage = 'music';
  const mark = value => { stage = value; onStage?.(value); };
  try {
    mark('music');
    const music = own(createMusicScriptModule({ dataRoot, openDatabase, debug }));
    mark('pan');
    const pan = own(createPanRuntimeModule({ dataRoot, openDatabase, configurationOwner, debug }));
    mark('cat');
    const cat = own(createCatScriptModule({ dataRoot, configurationOwner, accounts: pan.accounts, openDatabase, debug }));
    mark('source');
    const source = own(createSourceRuntimeModule({ dataRoot, openDatabase, platform, configurationOwner: sourceConfigurationOwner, debug }));
    mark('tmdb');
    const tmdb = own(createTMDBDataModule({ dataRoot, openDatabase, configurationOwner, debug }));
    mark('douban');
    const douban = own(createDoubanDataModule({ dataRoot, openDatabase, configurationOwner, debug }));
    mark('film');
    const film = own(createFilmPlaybackModule({ dataRoot, providers: Object.freeze({ cat: cat.port, source: source.port,
      pan: pan.port, tmdb: tmdb.port, douban: douban.port }), configurationOwner, openDatabase, debug }));
    mark('netease');
    const netease = own(createNeteaseTokenModule({ debug }));
    mark('music-platform');
    const musicPlatform = own(createMusicPlatformModule({ dataRoot, openDatabase, tokenProvider: netease.tokenProvider, debug }));
    const modules = [music, cat, source, pan, tmdb, douban, film, netease, musicPlatform];
    const owners = new Map(modules.map(module => [module.id, module]));
    return { modules, owners, ...(configurationOwner === 'native' ? { settingsChanged: createAppSettingsChanged(owners, debug, platform) } : {}) };
  } catch (error) {
    debug?.emit({ level: 'error', cat: 'runtime-node', sub: `${platform}.aggregate`, event: 'aggregate.assembly.error', data: { stage, dataRoot }, error });
    await closeModulesInOrder(created, { debug }).catch(() => {});
    throw error;
  }
}

/** Shared settings change handler across iOS and Windows aggregate entries. */
function createAppSettingsChanged(owners, debug, platform) {
  return async change => {
    const { block } = change;
    debug?.emit({ level: 'info', cat: 'runtime-bridge', sub: `${platform}.settings`, event: 'settings.changed', data: change });
    if (block === 'cat.sources') { await owners.get('cat').settingsChanged(change); await owners.get('film').settingsChanged(change); }
    else if (block === 'pan.accounts') await owners.get('pan').settingsChanged(change);
    else if (block === 'tmdb' || block === 'douban') await owners.get(block).settingsChanged(change);
    else await owners.get('film').settingsChanged(change);
  };
}
