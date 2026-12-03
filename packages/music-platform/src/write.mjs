// SPDX-License-Identifier: GPL-3.0-only
import { MusicPlatformError } from './errors.mjs';

export async function settleWrite(context, execute) {
  context.signal?.throwIfAborted();
  let status = 'notSent';
  const callbacks = {
    dispatched() { context.dispatched?.(); status = 'unknown'; },
    rejected() { status = 'rejected'; },
  };
  try { return { status: 'confirmed', ...await execute(callbacks), errorCode: null }; }
  catch (error) { return { status: error.beforeSend ? 'notSent' : status, errorCode: context.errorCode(error) }; }
}

export async function readback(write, read) {
  try { await write(); } catch {}
  return read();
}
