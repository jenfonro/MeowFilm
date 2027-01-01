import { closeModulesInOrder } from './bootstrap.mjs';
import { createMusicScriptModule } from './modules/music-script.mjs';
import { createCatScriptModule } from './modules/cat-script.mjs';
import { createSourceRuntimeModule } from './modules/source-runtime.mjs';
import { createPanRuntimeModule } from './modules/pan-runtime.mjs';
import { createTMDBDataModule, createDoubanDataModule } from './modules/metadata-data.mjs';
import { createFilmPlaybackModule } from './modules/film-playback.mjs';
import { createMusicPlatformModule } from './modules/music-platform.mjs';
import { createNeteaseTokenModule } from './modules/netease-token.mjs';
import { createSyncModule } from './modules/sync.mjs';

export { createAppRuntime } from './bootstrap.mjs';

/** Shared ten-module App assembly used by both iOS and Windows aggregate entries. */
export async function assembleAppModules({
  dataRoot,
  debug = null,
  platform,
  openDatabase,
  onStage,
}) {
  if (typeof openDatabase !== 'function') throw new TypeError('openDatabase must be a function');
  const created = [];
  const own = module => (created.push(module), module);
  let stage = 'music';
  const mark = value => { stage = value; onStage?.(value); };
  try {
    mark('sync');
    const sync = own(createSyncModule({ dataRoot, openDatabase, platform, debug }));
    mark('music');
    const music = own(createMusicScriptModule({ dataRoot, openDatabase, debug, syncOutbox: true }));
    mark('pan');
    const pan = own(createPanRuntimeModule({ dataRoot, openDatabase, debug, syncContext: sync.panContext }));
    mark('cat');
    const cat = own(createCatScriptModule({ dataRoot, configurationOwner: 'native', accounts: pan.accounts, panPort: pan.port, openDatabase, debug }));
    mark('source');
    const source = own(createSourceRuntimeModule({ dataRoot, openDatabase, platform, debug }));
    mark('tmdb');
    const tmdb = own(createTMDBDataModule({ dataRoot, openDatabase, debug }));
    mark('douban');
    const douban = own(createDoubanDataModule({ dataRoot, openDatabase, debug }));
    mark('film');
    const film = own(createFilmPlaybackModule({ dataRoot, providers: Object.freeze({ cat: cat.port,
      pan: pan.port, tmdb: tmdb.port, douban: douban.port }), openDatabase, debug, syncHooks: sync.filmHooks }));
    mark('netease');
    const netease = own(createNeteaseTokenModule({ debug }));
    mark('music-platform');
    const musicPlatform = own(createMusicPlatformModule({ dataRoot, openDatabase, tokenProvider: netease.tokenProvider, debug }));
    const modules = [music, cat, source, pan, tmdb, douban, film, netease, musicPlatform, sync];
    const owners = new Map(modules.map(module => [module.id, module]));
    return { modules, owners, settingsChanged: createAppSettingsChanged(owners, debug, platform) };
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
    else if (block === 'novel.sources') await owners.get('source').settingsChanged(change);
    else if (block === 'pan.accounts') await owners.get('pan').settingsChanged(change);
    else if (block === 'tmdb' || block === 'douban') await owners.get(block).settingsChanged(change);
    else await owners.get('film').settingsChanged(change);
  };
}
