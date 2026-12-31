import { createSyncService } from '@meowfilm/sync-runtime';
import { contracts } from '../contracts.mjs';

const SYNC_OPERATIONS = Object.freeze([
  'profile.get',
  'profile.save',
  'server.setup',
  'connect.resolveInitial',
  'connect.cancelPending',
  'password.change',
  'users.list',
  'users.create',
  'users.update',
  'users.delete',
  'package.export',
  'package.import',
  'subdir.migrate',
  'push.prepare',
  'push.execute',
  'trigger',
  'pull.ack',
  'shared.config.get',
  'shared.config.publish',
  'shared.musicCookies.get',
  'shared.musicCookies.publish',
  'queues.get',
  'queues.put',
  'app.foreground',
  'disconnect',
]);

export function createSyncModule({ dataRoot, openDatabase, platform, debug } = {}) {
  const service = createSyncService({ dataRoot, openDatabase, platform, debug });
  const spec = contracts.sync;
  const callService = async (operation, input) => {
    try {
      const value = await service.invoke(operation, input ?? {});
      return { ok: true, contract: spec.contract, value };
    } catch (error) {
      return {
        ok: false,
        contract: spec.contract,
        code: typeof error?.code === 'string' ? error.code : 'SYNC_FAILURE',
      };
    }
  };
  const methods = Object.freeze(Object.fromEntries(
    SYNC_OPERATIONS.map(operation => [spec.prefix + operation, input => callService(operation, input)]),
  ));
  return Object.freeze({
    id: 'sync',
    version: spec.version,
    contract: spec.contract,
    ready: service.ready,
    panContext: service.panContext,
    filmHooks: service.filmHooks,
    diagnostics: () => service.diagnostics(),
    methods,
    close: () => service.close(),
  });
}
