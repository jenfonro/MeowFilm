// SPDX-License-Identifier: GPL-3.0-only
import { MusicPlatformError } from './errors.mjs';
import { waitForFlight } from './flight.mjs';
import { cloneJSONValue } from '@meowfilm/runtime-bridge/json';

export function createPlatformCache() {
  const values = new Map(), flights = new Map();
  let bytes = 0;
  const sizeOf = value => Buffer.byteLength(JSON.stringify(value));
  const remove = key => { const row = values.get(key); if (row) { bytes -= row.bytes; values.delete(key); } };
  const diagnostics = () => ({ entries: values.size, bytes, inFlight: flights.size });
  const keyOf = (platform, account, parts) => JSON.stringify([platform, account?.scope ?? account?.cookie ?? 'anonymous', account?.generation ?? 0, parts]);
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
        const bytesForValue = sizeOf(value);
        if (flights.get(key) === flight && options.shouldCache?.(value) !== false && options.sessionCacheable !== false && expiresAt > nowMs && bytesForValue <= 4 * 1024 * 1024) {
          remove(key); values.set(key, { value: cloneJSONValue(value), bytes: bytesForValue, expiresAt }); bytes += bytesForValue;
          while (values.size > 128 || bytes > 4 * 1024 * 1024) remove(values.keys().next().value);
        }
        return value;
      }).finally(() => { if (flights.get(key) === flight) flights.delete(key); });
      flight.promise.catch(() => {});
    }
    return waitForFlight(flight, options.signal);
  }
  function clear(predicate = () => true) {
    let clearedEntries = 0, clearedBytes = 0;
    for (const [key, row] of values) if (predicate(key, row.value)) {
      ++clearedEntries; clearedBytes += row.bytes; remove(key);
    }
    for (const [key, flight] of flights) if (predicate(key)) { flights.delete(key); flight.controller.abort(new MusicPlatformError('CANCELLED')); }
    return { clearedEntries, clearedBytes };
  }
  return Object.freeze({ key: keyOf, get: key => values.get(key)?.value, set(key, value) { const bytesForValue = sizeOf(value); remove(key); values.set(key, { value, bytes: bytesForValue, expiresAt: Infinity }); bytes += bytesForValue; }, run, clear, diagnostics,
    async close() { clear(); } });
}
