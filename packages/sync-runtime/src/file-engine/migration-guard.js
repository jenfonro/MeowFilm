import { readPlainJSON } from './events.js';

export const MIGRATION_BACKOFF_MS = Object.freeze([5_000, 10_000, 15_000, 30_000]);
export const MIGRATION_MAX_WAIT_MS = 30 * 60_000;

/**
 * Inspect _migration_lock.json for OpenList (admin or standard user) or WebDAV.
 * Returns normalized status:
 * - { status: 'none' }
 * - { status: 'in_progress', isInitiator, lock }
 * - { status: 'completed', toRoot, lock }
 * - { status: 'failed', error, lock }
 */
export async function inspectMigrationLock(adapter, lockPath, selfDeviceId) {
  // R1-09: Only missing file (null) returns 'none'; propagate network/auth/parse errors.
  const res = await readPlainJSON(adapter, lockPath);
  const lock = res?.value;
  if (!lock || typeof lock !== 'object') {
    return { status: 'none', lock: null };
  }
  const status = lock.status;
  if (status === 'in_progress') {
    return {
      status: 'in_progress',
      isInitiator: lock.initiatorDeviceId === selfDeviceId,
      lock,
    };
  }
  if (status === 'completed') {
    return {
      status: 'completed',
      toRoot: typeof lock.toRoot === 'string' ? lock.toRoot : '',
      lock,
    };
  }
  if (status === 'failed') {
    return {
      status: 'failed',
      error: typeof lock.error === 'string' ? lock.error : 'MIGRATION_FAILED',
      lock,
    };
  }
  return { status: 'none', lock: null };
}

/**
 * Foreground-only controlled backoff poller for migration wait state (5s -> 10s -> 15s -> 30s, max 30 min).
 * Zero polling in normal state; stops on background, probes immediately on foreground return.
 */
export class MigrationBackoffPoller {
  #timer = null;
  #stepIndex = 0;
  #startedAtMs = 0;
  #active = false;
  #foreground = true;
  #inFlight = false;
  #onProbe;
  #onTimeout;

  constructor({ onProbe, onTimeout }) {
    this.#onProbe = onProbe;
    this.#onTimeout = onTimeout;
  }

  get active() { return this.#active; }
  get foreground() { return this.#foreground; }

  start() {
    if (this.#active) return;
    this.#active = true;
    this.#stepIndex = 0;
    this.#startedAtMs = Date.now();
    if (this.#foreground) {
      this.#scheduleNext();
    }
  }

  stop() {
    this.#active = false;
    this.#stepIndex = 0;
    this.#startedAtMs = 0;
    if (this.#timer) {
      clearTimeout(this.#timer);
      this.#timer = null;
    }
  }

  setForeground(isForeground) {
    const next = Boolean(isForeground);
    if (this.#foreground === next) return;
    this.#foreground = next;
    if (!this.#active) return;
    if (!next) {
      if (this.#timer) {
        clearTimeout(this.#timer);
        this.#timer = null;
      }
      return;
    }
    // Returned to foreground while waiting -> probe immediately once!
    if (this.#timer) {
      clearTimeout(this.#timer);
      this.#timer = null;
    }
    void this.#runProbe();
  }

  #scheduleNext() {
    if (!this.#active || !this.#foreground) return;
    const elapsed = Date.now() - this.#startedAtMs;
    if (elapsed >= MIGRATION_MAX_WAIT_MS) {
      this.stop();
      void Promise.resolve(this.#onTimeout?.());
      return;
    }
    const delay = MIGRATION_BACKOFF_MS[Math.min(this.#stepIndex, MIGRATION_BACKOFF_MS.length - 1)];
    this.#stepIndex = Math.min(this.#stepIndex + 1, MIGRATION_BACKOFF_MS.length - 1);
    this.#timer = setTimeout(() => {
      this.#timer = null;
      void this.#runProbe();
    }, delay);
    this.#timer.unref?.();
  }

  async #runProbe() {
    if (!this.#active || !this.#foreground || this.#inFlight) return;
    this.#inFlight = true;
    try {
      const done = await this.#onProbe();
      if (done) {
        this.stop();
        return;
      }
    } catch {
      // Keep waiting until timeout or next foreground probe.
    } finally {
      this.#inFlight = false;
    }
    if (this.#active && this.#foreground) {
      this.#scheduleNext();
    }
  }
}
