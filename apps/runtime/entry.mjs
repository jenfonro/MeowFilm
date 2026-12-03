import { createAppRuntime, closeModulesInOrder } from './bootstrap.mjs';
import { APP_SETTINGS_BLOCKS } from './native-settings.mjs';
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
  settings = null,
  debug = null,
  platform,
  openDatabase,
  sourceConfigurationOwner = 'runtime',
  onStage,
}) {
  if (typeof openDatabase !== 'function') throw new TypeError('openDatabase must be a function');
  const created = [];
  const own = module => (created.push(module), module);
  let stage = 'music';
  const mark = value => { stage = value; onStage?.(value); };
  try {
    mark('music');
    const music = own(createMusicScriptModule({ dataRoot, openDatabase, debug }));
    mark('pan');
    const pan = own(createPanRuntimeModule({ dataRoot, openDatabase, ...(settings ? { store: settings.accounts('pan.accounts') } : {}), debug }));
    mark('cat');
    const cat = own(createCatScriptModule({ dataRoot,
      ...(settings ? { configuration: { read: () => settings.read('cat.sources'), reload: () => settings.reload('cat.sources') } } : {}),
      accounts: pan.accounts, openDatabase, debug }));
    mark('source');
    const source = own(createSourceRuntimeModule({ dataRoot, openDatabase, platform, configurationOwner: sourceConfigurationOwner, debug }));
    mark('tmdb');
    const tmdb = own(createTMDBDataModule({ dataRoot, openDatabase, nativeSettings: settings, debug }));
    mark('douban');
    const douban = own(createDoubanDataModule({ dataRoot, openDatabase, nativeSettings: settings, debug }));
    mark('film');
    const film = own(createFilmPlaybackModule({ dataRoot, providers: Object.freeze({ cat: cat.port, source: source.port,
      pan: pan.port, tmdb: tmdb.port, douban: douban.port }), nativeSettings: settings, openDatabase, debug }));
    mark('netease');
    const netease = own(createNeteaseTokenModule({ debug }));
    mark('music-platform');
    const musicPlatform = own(createMusicPlatformModule({ dataRoot, openDatabase, tokenProvider: netease.tokenProvider, debug }));
    const modules = [music, cat, source, pan, tmdb, douban, film, netease, musicPlatform];
    const owners = new Map(modules.map(module => [module.id, module]));
    return { modules, owners, settingsChanged: settings ? createAppSettingsChanged(owners, settings, debug, platform) : undefined };
  } catch (error) {
    debug?.emit({ level: 'error', cat: 'runtime-node', sub: `${platform}.aggregate`, event: 'aggregate.assembly.error', data: { stage, dataRoot }, error });
    await closeModulesInOrder(created, { debug }).catch(() => {});
    throw error;
  }
}

/** Shared settings change handler across iOS and Windows aggregate entries. */
function createAppSettingsChanged(owners, settings, debug, platform) {
  return async block => {
    if (!APP_SETTINGS_BLOCKS.has(block)) {
      throw Object.assign(new Error('INVALID_REQUEST'), { code: 'INVALID_REQUEST' });
    }
    debug?.emit({
      level: 'info',
      cat: 'runtime-bridge',
      sub: `${platform}.settings`,
      event: 'settings.changed',
      data: { block },
    });
    if (block === 'cat.sources') await owners.get('cat').settingsChanged();
    else if (block === 'pan.accounts') await owners.get('pan').settingsChanged();
    else {
      await settings.reload(block);
      if (block === 'tmdb' || block === 'douban') owners.get(block).settingsChanged();
    }
    if (['film.rules', 'film.preferences', 'film.video-sources', 'cat.sources'].includes(block))
      await owners.get('film').settingsChanged(block);
  };
}
