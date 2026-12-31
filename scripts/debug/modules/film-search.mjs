import { redactUrls } from '../output.mjs';

async function invoke(request, method, input) {
  const { data } = await request('POST', '/debug/v1/runtime/invoke', { method, input });
  const { httpStatus, response } = data;
  if (httpStatus >= 400 || response?.ok === false) {
    const code = response?.code ?? response?.error?.code ?? `HTTP_${httpStatus}`;
    throw new Error(`${method}: ${code}`);
  }
  return response.value;
}

export async function waitSearch({ request, sessionId, minCards = 0, settled = true, timeout = 90000, release = false, attachmentId }) {
  const deadline = Date.now() + timeout;
  if (release && (!sessionId?.trim() || !attachmentId?.trim())) {
    throw new Error('Releasing a search requires both sessionId and attachmentId');
  }
  if (!sessionId) {
    const logDeadline = Math.min(deadline, Date.now() + 15000);
    while (!sessionId && Date.now() < logDeadline) {
      const { data } = await request('GET', '/debug/v1/logs/tail?cat=search&limit=20');
      sessionId = data.events.findLast(item => item.event === 'search.open')?.data?.sessionId ??
        data.events.findLast(item => (item.event === 'open.ok' || ['film.search', 'session'].includes(item.sub)) &&
          item.data?.sessionId)?.data.sessionId;
      if (!sessionId) await new Promise(r => setTimeout(r, 250));
    }
    if (!sessionId) throw new Error('Unable to find sessionId in recent search.open logs');
  }
  let failure;
  try {
    do {
      const snapshot = await invoke(request, 'film.search.snapshot', { sessionId });
      if ((!settled || snapshot.loading === false) && snapshot.cards.length >= minCards) {
        const cards = redactUrls(snapshot.cards.slice(0, 10));
        return { sessionId, query: snapshot.query, loading: snapshot.loading, revision: snapshot.revision, cardCount: snapshot.cards.length, cards };
      }
      await new Promise(r => setTimeout(r, 250));
    } while (Date.now() < deadline);
    throw new Error('Timed out waiting for film search to settle');
  } catch (error) {
    failure = error;
    throw error;
  } finally {
    if (release) {
      try {
        await invoke(request, 'film.search.release', { sessionId, attachmentId });
      } catch (error) {
        if (!failure) throw error;
        throw new AggregateError([failure, error], `${failure.message}; release failed: ${error.message}`);
      }
    }
  }
}
