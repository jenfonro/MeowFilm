// SPDX-License-Identifier: GPL-3.0-only
import { waitForFlight } from './flight.mjs';
import { isRawJSON } from '@meowfilm/runtime-bridge/json';

function estimateBytes(value) {
  if (value === null || value === undefined) return 4;
  if (typeof value === 'string') return value.length * 2 + 2;
  if (typeof value !== 'object') return 8;
  if (isRawJSON(value)) return value.rawJSON.length;
  if (Array.isArray(value)) {
    let sum = 2;
    for (let i = 0; i < value.length; i++) sum += estimateBytes(value[i]) + 1;
    return sum;
  }
  let sum = 2;
  for (const key in value) {
    if (Object.hasOwn(value, key)) sum += key.length * 2 + 4 + estimateBytes(value[key]);
  }
  return sum;
}

export function createPlatformCache() {
  const values = new Map(), flights = new Map();
  const pending = new Set();
  let bytes = 0;
  const remove = key => { const row = values.get(key); if (row) { bytes -= row.bytes; values.delete(key); } };
  const diagnostics = () => ({ entries: values.size, bytes, inFlight: flights.size });
  const keyOf = (platform, account, parts) => JSON.stringify([platform, account?.scope ?? account?.cookie ?? 'anonymous', parts]);
  function run(key, options, execute) {
    const cached = values.get(key);
    if (!options.refresh && cached) {
      if (cached.expiresAt > Date.now()) { values.delete(key); values.set(key, cached); return Promise.resolve(cached.value); }
      remove(key);
    }
    let flight = flights.get(key);
    if (!flight || options.refresh) {
      const controller = new AbortController(), waiters = new Set();
      flight = { controller, waiters };
      flights.set(key, flight);
      flight.promise = Promise.resolve().then(() => execute(flight.controller)).then(value => {
        const nowMs = Date.now(), ttlMs = options.ttlMs ?? 3600000;
        const explicitExpiry = typeof value?.expiresAt === 'number' ? value.expiresAt : Infinity;
        const expiresAt = Math.min(nowMs + ttlMs, explicitExpiry);
        if (Array.isArray(value?.sections) && value.expiresAt === undefined) value = { ...value, expiresAt };
        if (!flight.discardMemory && flights.get(key) === flight && options.shouldCache?.(value) !== false && options.sessionCacheable !== false && expiresAt > nowMs) {
          const bytesForValue = estimateBytes(value);
          if (bytesForValue <= 4 * 1024 * 1024) {
            remove(key); values.set(key, { value, bytes: bytesForValue, expiresAt }); bytes += bytesForValue;
            while (values.size > 128 || bytes > 4 * 1024 * 1024) remove(values.keys().next().value);
          }
        }
        return value;
      }).finally(() => { pending.delete(flight.promise); if (flights.get(key) === flight) flights.delete(key); });
      pending.add(flight.promise);
      flight.promise.catch(() => {});
    }
    return waitForFlight(flight, options.signal);
  }
  function clear(predicate = () => true) {
    let clearedEntries = 0, clearedBytes = 0;
    for (const [key, row] of values) if (predicate(key, row.value)) {
      ++clearedEntries; clearedBytes += row.bytes; remove(key);
    }
    for (const [key, flight] of flights) if (predicate(key)) { flights.delete(key); flight.discardMemory = true; }
    return { clearedEntries, clearedBytes };
  }
  return Object.freeze({ key: keyOf, run, clear, diagnostics,
    async close() { clear(); await Promise.allSettled([...pending]); } });
}
