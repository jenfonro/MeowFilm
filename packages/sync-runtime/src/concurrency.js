import { SyncError } from './errors.js';

export const FILE_PULL_CONCURRENCY = 6;
export const FILE_WRITE_CONCURRENCY = 4;

/**
 * Run an async worker over items with bounded concurrency, preserving input order.
 * On first error or shouldStop(), stops dispatching new items, waits for all in-flight
 * workers to settle physically, re-checks shouldStop(), and rethrows the first error.
 */
export async function mapBounded(items, limit, worker, { shouldStop } = {}) {
  if (shouldStop?.()) {
    throw new SyncError('CANCELLED');
  }
  const list = Array.isArray(items) ? items : [...items];
  if (list.length === 0) return [];

  const maxWorkers = Math.max(1, Math.min(Number.isSafeInteger(limit) && limit > 0 ? limit : 1, list.length));
  const results = new Array(list.length);
  let nextIndex = 0;
  let stopped = false;
  let firstError = null;

  const runWorker = async () => {
    while (true) {
      if (stopped) break;
      if (shouldStop?.()) {
        stopped = true;
        if (firstError === null) firstError = new SyncError('CANCELLED');
        break;
      }
      const index = nextIndex++;
      if (index >= list.length) break;
      try {
        results[index] = await worker(list[index], index);
      } catch (error) {
        stopped = true;
        if (firstError === null) firstError = error;
        break;
      }
    }
  };

  const workers = Array.from({ length: maxWorkers }, () => runWorker());
  await Promise.all(workers);

  if (firstError === null && shouldStop?.()) {
    firstError = new SyncError('CANCELLED');
  }
  if (firstError !== null) {
    throw firstError;
  }
  return results;
}
