import { redactUrls } from '../output.mjs';

async function invoke(endpoint, method, input, token) {
  const response = await fetch(`${endpoint}/debug/v1/runtime/invoke`, { method: 'POST', headers: { 'content-type': 'application/json', ...(token ? { 'X-Meow-Debug-Token': token } : {}) }, body: JSON.stringify({ method, input }) });
  const body = await response.json(); if (!response.ok) throw new Error(JSON.stringify(body)); return body.data?.response?.value;
}
export async function waitSearch({ endpoint, token, sessionId, minCards = 0, settled = true, timeout = 90000, release = false }) {
  const deadline = Date.now() + timeout; let snapshot;
  if (!sessionId) {
    const logDeadline = Math.min(deadline, Date.now() + Math.min(timeout, 15000));
    while (!sessionId && Date.now() < logDeadline) {
      const response = await fetch(`${endpoint}/debug/v1/logs/tail?cat=search&limit=20`); const body = await response.json();
      const logs = body.data?.events ?? body.data?.entries ?? body.data?.items ?? body.data ?? [];
      const latest = Array.isArray(logs) ? logs.toReversed() : [];
      sessionId = latest.find(item => item?.event === 'search.open')?.data?.sessionId ??
        latest.find(item => (item?.event === 'open.ok' || ['film.search', 'session'].includes(item?.sub)) && item?.data?.sessionId)?.data?.sessionId;
      if (!sessionId) await new Promise(r => setTimeout(r, 250));
    }
    if (!sessionId) throw new Error('Unable to find sessionId in recent search.open logs');
  }
  try {
  do {
    snapshot = await invoke(endpoint, 'film.search.snapshot', { sessionId }, token);
    if ((!settled || snapshot?.loading === false) && (snapshot?.cards?.length ?? 0) >= minCards) {
      const cards = redactUrls((snapshot.cards ?? []).slice(0, 10));
      return { sessionId, query: snapshot.query, loading: snapshot.loading, revision: snapshot.revision, cardCount: snapshot.cards?.length ?? 0, cards };
    }
    await new Promise(r => setTimeout(r, 250));
  } while (Date.now() < deadline);
  throw new Error('Timed out waiting for film search to settle');
  } finally { if (release && sessionId) await invoke(endpoint, 'film.search.release', { sessionId }, token); }
}

