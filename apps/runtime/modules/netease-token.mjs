import { createNeteaseTokenProvider } from '@meowfilm/netease-token';
import { contracts } from '../contracts.mjs';

export function createNeteaseTokenModule({ debug } = {}) {
  const activeProvider = createNeteaseTokenProvider({ debug });
  const spec = contracts.netease;
  return Object.freeze({
    id: 'netease', version: spec.version, contract: spec.contract,
    diagnostics: () => activeProvider.diagnostics(),
    tokenProvider: Object.freeze({ get: options => activeProvider.get(options) }),
    methods: Object.freeze({}),

    close: () => activeProvider.close(),
  });
}
