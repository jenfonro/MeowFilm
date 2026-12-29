import { randomUUID } from 'node:crypto';
import { ScriptHostError } from '@meowfilm/script-host';
import { cloneJSONValue } from '@meowfilm/runtime-bridge/json';
import { validateSession } from '@meowfilm/runtime-bridge';
import { createSnapshotStream } from '@meowfilm/runtime-bridge/sse';

/** Pending native presentation belongs to the exact request signal and profile. */
export function createSourceWebBroker() {
  const pending = new Map();
  const listeners = new Set();
  let sequence = 1;
  const notify = () => { sequence += 1; for (const listener of [...listeners]) listener(); };
  let closed = false;
  return {
    interact({ profile, mode, request, signal, scope }) {
      if (closed || signal.aborted) return Promise.reject(new ScriptHostError('CANCELLED'));
      return new Promise((resolve, reject) => {
        const id = randomUUID();
        const finish = (error, value) => {
          if (!pending.delete(id)) return;
          if (!closed) notify();
          signal.removeEventListener('abort', abort);
          if (error) reject(error);
          else resolve(value);
        };
        const abort = () => finish(new ScriptHostError('CANCELLED'));
        pending.set(id, { profile, signal,
          value: { id, installationId: scope.installationId, ...(scope.callId ? { callId: scope.callId } : {}), mode, request: cloneJSONValue(request) },
          finish });
        signal.addEventListener('abort', abort, { once: true });
        if (signal.aborted) abort();
        else notify();
      });
    },
    pendingCount() {
      return pending.size;
    },
    activeEventStreams: () => listeners.size,
    events(sessionId, after, signal) {
      validateSession({ sessionId });
      if (closed) throw new ScriptHostError('HOST_CLOSED');
      return createSnapshotStream({ listeners, isClosed: () => closed, getSequence: () => sequence,
        getSnapshot: () => ({ sessionId, sequence, requests: [...pending.values()].map(item => cloneJSONValue(item.value)) }), after, signal });
    },
    respond({ id, result, cancelled }) {
      if (closed) throw new ScriptHostError('HOST_CLOSED');
      const item = pending.get(id);
      if (!item || item.signal.aborted) throw new ScriptHostError('STALE_SESSION');
      item.finish(cancelled ? new ScriptHostError('CANCELLED') : null, result ?? null);
      return { accepted: true };
    },
    retire(prefix, except = '') {
      for (const item of pending.values()) {
        const kept = except && (item.profile === except || item.profile.startsWith(`${except}:`));
        if (item.profile.startsWith(prefix) && !kept) {
          item.finish(new ScriptHostError('CANCELLED'));
        }
      }
    },
    close() {
      if (closed) return;
      closed = true;
      for (const item of [...pending.values()]) item.finish(new ScriptHostError('CANCELLED'));
      for (const listener of [...listeners]) listener();
    },
  };
}
