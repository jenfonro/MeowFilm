async function request(endpoint, path, token) {
  const response = await fetch(`${endpoint}${path}`, { headers: token ? { 'X-Meow-Debug-Token': token } : {} }); const value = await response.json();
  if (!response.ok) throw new Error(JSON.stringify(value)); return value;
}

export async function waitPlayback({ endpoint, token, options = {} }) {
  const deadline = Date.now() + Number(options.timeout ?? 45000);
  let pb;
  do {
    const response = await request(endpoint, '/debug/v1/playback/state', token);
    let domain = options.domain ?? response.data?.activeOwner;
    if (!domain) {
      const state = await request(endpoint, '/debug/v1/ui/state', token);
      const target = state.data?.target ?? '';
      domain = String(target).startsWith('film.') ? 'film' : ['music.player', 'music.queue'].includes(target) ? 'music' : undefined;
    }
    if (!domain) throw new Error('Cannot infer playback domain; specify --domain film|music');
    pb = response.data?.[domain];
    const requestedError = options.state === 'error' || options.state === 'unavailable' || ['failed', 'error', 'unavailable'].includes(options.stage);
    if (options.failFast !== false && !requestedError && (['error', 'unavailable'].includes(pb?.state) || ['failed', 'error', 'unavailable'].includes(pb?.stage) || (typeof pb?.lastError === 'string' && pb.lastError.length))) throw new Error(pb.lastError || `Playback failed: ${pb?.state}/${pb?.stage}`);
    const pictures = pb?.diagnostics?.submittedPictures ?? pb?.submittedPictures ?? 0;
    const size = pb?.videoSize ?? {};
    const ok = (!options.state || pb?.state === options.state) && (!options.stage || pb?.stage === options.stage) && pictures >= Number(options.minPictures ?? 0) && Number(pb?.positionSec ?? 0) >= Number(options.minPosition ?? 0) && (!options.requireCanSeek || pb?.canSeek === true) && (!options.requireVideoSize || ((size.width ?? 0) > 0 && (size.height ?? 0) > 0)) && (pb?.audioTracks?.length ?? 0) >= Number(options.minAudioTracks ?? 0) && (pb?.subtitleTracks?.length ?? 0) >= Number(options.minSubtitleTracks ?? 0);
    if (ok) return pb;
    await new Promise(r => setTimeout(r, 250));
  } while (Date.now() < deadline);
  throw new Error('Timed out waiting for playback conditions');
}
