import { createAuthOperations } from './auth.mjs';
import { createQrOperations } from './qr.mjs';
import { createSmsOperations } from './sms.mjs';

export function createAccountOperations() {
  const auth = createAuthOperations(), qr = createQrOperations(), sms = createSmsOperations();
  const { verifyTxFeedback, ...operations } = auth;
  return { operations: { ...operations, ...qr.operations, ...sms }, verifyTxFeedback, invalidate: qr.invalidate, close: qr.close };
}
