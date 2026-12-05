import { createPanService } from '@meowfilm/pan-runtime';
import { contracts } from '../contracts.mjs';

const PAN_OPERATIONS = Object.freeze(['providers', 'settings.get', 'settings.set', 'settings.clear',
  'login.start', 'login.poll', 'login.cancel', 'list', 'play', 'refresh']);

export function createPanRuntimeModule(options) {
  const service = createPanService(options);
  const spec = contracts.pan;
  const methods = Object.freeze(Object.fromEntries(PAN_OPERATIONS.map(operation => [spec.prefix + operation,
    async (input, context) => ({ ok: true, contract: spec.contract,
      value: await service.invoke(operation, input, context) })])));
  const port = Object.freeze({ ready: () => service.ready,
    'settings.get': (params, context) => methods['pan.settings.get'](params, context),
    list: (params, context) => methods['pan.list'](params, context),
    play: (params, context) => methods['pan.play'](params, context), accounts: service.accounts });
  return Object.freeze({
    id: 'pan', version: spec.version, contract: spec.contract,
    ready: service.ready,
    accounts: service.accounts,
    port,
    settingsChanged: change => service.settingsChanged(change),
    diagnostics: () => service.diagnostics(),
    methods,
    close: () => service.close(),
  });
}
