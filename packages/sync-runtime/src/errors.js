export class SyncError extends Error {
  constructor(code, { message, details, status, cause } = {}) {
    super(message || code);
    this.name = 'SyncError';
    this.code = code;
    if (details !== undefined) this.details = details;
    if (status !== undefined) this.status = status;
    if (cause !== undefined) this.cause = cause;
  }
}

export function fail(code, options = {}) {
  throw new SyncError(code, options);
}

export function requireValue(condition, code = 'INVALID_REQUEST', options) {
  if (!condition) throw new SyncError(code, options);
}

export function object(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

export function plain(value) {
  if (!object(value)) return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

export function text(value) {
  return typeof value === 'string' ? value.trim() : '';
}

export function safeInt(value) {
  return Number.isSafeInteger(value);
}

export function nonNegativeInt(value) {
  return Number.isSafeInteger(value) && value >= 0;
}
