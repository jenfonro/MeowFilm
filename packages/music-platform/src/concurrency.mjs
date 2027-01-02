// SPDX-License-Identifier: GPL-3.0-only

export async function mapConcurrent(items, limit, action) {
  if (items.length === 0) return [];
  const results = new Array(items.length);
  let next = 0, hasError = false, firstError;
  const worker = async () => {
    while (!hasError) {
      const index = next++;
      if (index >= items.length) return;
      try { results[index] = await action(items[index], index); }
      catch (error) {
        if (!hasError) { hasError = true; firstError = error; }
        return;
      }
    }
  };
  const workers = Array.from({ length: Math.min(limit, items.length) }, worker);
  await Promise.allSettled(workers);
  if (hasError) throw firstError;
  return results;
}
