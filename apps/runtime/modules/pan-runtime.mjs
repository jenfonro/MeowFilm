import { createPanService } from '@meowfilm/pan-runtime';
import { contracts } from '../contracts.mjs';

const PAN_OPERATIONS = Object.freeze(['login.start', 'login.poll', 'login.cancel', 'refresh', 'settings.get']);

export function createPanRuntimeModule(options) {
  const service = createPanService(options);
  const spec = contracts.pan;
  const callService = async (operation, input, context) => { try { return { ok: true, contract: spec.contract, value: await service.invoke(operation, input, context) }; } catch (error) { return { ok: false, contract: spec.contract, code: error?.code ?? 'PAN_FAILURE' }; } };
  const methods = Object.freeze(Object.fromEntries(PAN_OPERATIONS.map(operation => [spec.prefix + operation, (input, context) => callService(operation, input, context)])));
  const port = Object.freeze({ ready: () => service.ready,
    'settings.get': (params, context) => callService('settings.get', params, context),
    list: (params, context) => callService('list', params, context),
    play: (params, context) => callService('play', params, context),
    sharedRevision: () => service.sharedRevision(),
    accounts: service.accounts });
  return Object.freeze({
    id: 'pan', version: spec.version, contract: spec.contract,
    ready: service.ready,
    accounts: service.accounts,
    port,
    settingsChanged: change => service.settingsChanged(change),
    rebind: () => service.rebind(),
    diagnostics: () => service.diagnostics(),
    methods,
    close: () => service.close(),
  });
}
