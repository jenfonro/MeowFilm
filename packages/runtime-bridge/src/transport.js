import http from 'node:http';
import https from 'node:https';
import { performance } from 'node:perf_hooks';
import { createBrotliDecompress, createGunzip, createInflate } from 'node:zlib';

const redirects = new Set([301, 302, 303, 307, 308]);
const decompressors = { gzip: createGunzip, 'x-gzip': createGunzip, deflate: createInflate, br: createBrotliDecompress };

export function createTransport({ error, debug, debugCat, debugSub }) {
  const sockets = new Map(), requests = new Set(), operations = new Set();
  let closed = false, closing;

  function address(value, code) {
    let url;
    try { url = new URL(value); }
    catch (cause) { throw error(code, { cause }); }
    if (url.protocol !== 'http:' && url.protocol !== 'https:') throw error(code, {});
    url.hash = '';
    return url;
  }

  function headerObject(input) {
    try {
      return Object.fromEntries(Object.entries(input).map(([name, value]) => {
        http.validateHeaderName(name);
        http.validateHeaderValue(name, value);
        return [name.toLowerCase(), value];
      }));
    } catch (cause) { throw error('INVALID_REQUEST', { cause }); }
  }

  function track(socket) {
    if (socket.closed || sockets.has(socket)) return;
    const drained = new Promise(resolve => socket.once('close', () => {
      sockets.delete(socket);
      resolve();
    }));
    sockets.set(socket, drained);
    if (closed) socket.destroy();
  }

  function agent(Type) {
    const instance = new Type({ keepAlive: true });
    const create = instance.createConnection;
    instance.createConnection = function (...args) {
      const socket = create.apply(this, args);
      if (socket) track(socket);
      return socket;
    };
    return instance;
  }
  const agents = { 'http:': agent(http.Agent), 'https:': agent(https.Agent) };

  function exchange(url, method, headers) {
    return new Promise((resolve, reject) => {
      let request, response, settled = false, requestClosed = false, responseClosed = true;
      let ended = false, outcome, failure, socket, socketClosed = true;
      let chunks = [], length = 0;
      const streams = new Set();

      function finish() {
        // On success, Node may return the socket to the agent before the exchange settles.
        if (settled || !requestClosed || !responseClosed || streams.size ||
            failure && !socketClosed || !failure && !ended) return;
        settled = true;
        socket?.removeListener('close', socketClose);
        requests.delete(request);
        chunks = [];
        if (failure) reject(failure);
        else resolve(outcome);
      }
      function fail(fault) {
        failure ??= fault;
        chunks = [];
        if (response?.readableEnded && response.socket === null) {
          // Node has transferred this socket back to the keep-alive agent.
          // A later decoder failure only owns the remaining exchange streams.
          socket?.removeListener('close', socketClose);
          socket = undefined;
          socketClosed = true;
        }
        for (const stream of streams) stream.destroy();
        response?.destroy();
        request?.destroy();
        socket?.destroy();
        finish();
      }
      function socketClose() { socketClosed = true; finish(); }
      const connectionError = cause => error(closed ? 'CLOSED' : 'NETWORK_ERROR', { cause });

      try {
        request = (url.protocol === 'https:' ? https : http).request(url, {
          method, headers, agent: agents[url.protocol],
        });
        requests.add(request);
        request.on('socket', value => {
          track(value);
          socket = value;
          socketClosed = value.closed;
          if (!socketClosed) value.once('close', socketClose);
          if (failure) value.destroy();
        });
        request.on('error', cause => fail(connectionError(cause)));
        request.once('close', () => {
          requestClosed = true;
          if (!response && !failure) fail(connectionError());
          finish();
        });
        request.once('response', incoming => {
          response = incoming;
          responseClosed = false;
          incoming.once('close', () => {
            responseClosed = true;
            if (!incoming.complete && !failure) fail(connectionError());
            finish();
          });
          incoming.on('error', cause => fail(connectionError(cause)));
          incoming.once('aborted', () => fail(connectionError()));
          if (failure) { incoming.destroy(); return; }

          let output = incoming;
          const encoding = incoming.headers['content-encoding'];
          const encodings = encoding === undefined || method === 'HEAD' ||
            [204, 205, 304].includes(incoming.statusCode) ? [] :
            String(encoding).split(',').map(value => value.trim().toLowerCase()).reverse();
          try {
            for (const name of encodings) {
              if (name === 'identity') continue;
              if (!Object.hasOwn(decompressors, name)) throw error('UPSTREAM_FORMAT', {});
              const stream = decompressors[name]();
              streams.add(stream);
              stream.on('error', cause => fail(error('UPSTREAM_FORMAT', { cause })));
              stream.once('close', () => { streams.delete(stream); finish(); });
              output = output.pipe(stream);
            }
          } catch (cause) { fail(error('UPSTREAM_FORMAT', { cause })); return; }
          const responseHeaders = { ...incoming.headers };
          if (output !== incoming) {
            delete responseHeaders['content-encoding'];
            delete responseHeaders['content-length'];
          }
          output.on('data', bytes => {
            if (failure) return;
            chunks.push(bytes);
            length += bytes.length;
          });
          output.once('end', () => {
            if (failure) return;
            ended = true;
            outcome = { status: incoming.statusCode, headers: responseHeaders,
              body: chunks.length === 1 ? chunks[0] : Buffer.concat(chunks, length), url: url.href };
            finish();
          });
        });
        request.end();
      } catch (cause) {
        if (request) fail(connectionError(cause));
        else { requestClosed = true; fail(connectionError(cause)); }
      }
    });
  }

  async function requestUpstream({ url: initial, method = 'GET', headers: inputHeaders = {}, follow = 0 }) {
    let url = address(initial, 'INVALID_REQUEST');
    const headers = headerObject(inputHeaders);
    for (let hop = 0; ; hop++) {
      const startedAt = debug ? performance.now() : 0;
      const target = url.href;
      debug?.emit({ level: 'debug', cat: debugCat, sub: debugSub, event: 'http.request',
        data: { url: target, method, headers, body: null } });
      try {
        if (closed) throw error('CLOSED', {});
        const response = await exchange(url, method, headers);
        debug?.emit({ level: 'debug', cat: debugCat, sub: debugSub, event: 'http.response',
          durationMs: performance.now() - startedAt, data: { ...response, method } });
        if (!follow || !redirects.has(response.status) || !response.headers.location) return response;
        if (hop >= follow) throw error('UPSTREAM_HTTP', {});
        let next;
        try { next = new URL(response.headers.location, url); }
        catch (cause) { throw error('UPSTREAM_FORMAT', { cause }); }
        url = address(next, 'UPSTREAM_FORMAT');
      } catch (failure) {
        debug?.emit({ level: 'warn', cat: debugCat, sub: debugSub, event: 'http.error',
          durationMs: performance.now() - startedAt, data: { url: target, method, code: failure.code }, error: failure });
        throw failure;
      }
    }
  }

  function request(options) {
    if (closed) return Promise.reject(error('CLOSED', {}));
    const work = requestUpstream(options);
    operations.add(work);
    work.then(() => operations.delete(work), () => operations.delete(work));
    return work;
  }

  function close() {
    if (closing) return closing;
    closed = true;
    closing = (async () => {
      for (const request of requests) request.destroy();
      for (const instance of Object.values(agents)) instance.destroy();
      for (const socket of sockets.keys()) socket.destroy();
      await Promise.allSettled([...operations]);
      while (sockets.size) await Promise.all(sockets.values());
    })();
    return closing;
  }

  return { request, close };
}
