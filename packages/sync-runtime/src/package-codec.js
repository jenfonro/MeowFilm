import { createCipheriv, createDecipheriv, hkdfSync, randomBytes } from 'node:crypto';
import { fail, object, requireValue } from './errors.js';
import { normalizeEndpoint, normalizeRemotePath, PROVIDER_ORDER } from './canonical-json.js';

const PACKAGE_FORMAT = 'meowfilm.sync.connect';
const PACKAGE_VERSION = 1;
const WEBDAV_PREFIX = 'meowfilm-sync-v1:';
const WEBDAV_AAD = Buffer.from('meowfilm-sync-v1', 'utf8');
const WEBDAV_KDF_INFO = Buffer.from('meowfilm-sync-webdav-connect-v1', 'utf8');
// Fixed protocol-domain secret for WebDAV server connect-package obfuscation/encryption.
const WEBDAV_KDF_IKM = Buffer.from('meowfilm.sync.connect.webdav.v1.aes256gcm', 'utf8');
const SALT_BYTES = 16;
const IV_BYTES = 12;
const TAG_BYTES = 16;

function normalizePresets(raw = {}) {
  requireValue(object(raw), 'INVALID_REQUEST', { details: { field: 'presets' } });
  const musicSyncMode = raw.musicSyncMode === 'shared' ? 'shared' : 'server';
  const novelFollowServer = raw.novelFollowServer !== false;
  return { musicSyncMode, novelFollowServer };
}

function deriveKey(salt) {
  return Buffer.from(hkdfSync('sha256', WEBDAV_KDF_IKM, salt, WEBDAV_KDF_INFO, 32));
}

export function exportConnectPackage(input) {
  requireValue(object(input), 'INVALID_REQUEST');
  const provider = input.provider;
  requireValue(PROVIDER_ORDER.includes(provider), 'INVALID_REQUEST', { details: { field: 'provider' } });
  const mode = input.mode === 'single' ? 'single' : 'server';
  const endpoint = normalizeEndpoint(input.endpoint);
  const presets = normalizePresets(input.presets ?? {});

  if (provider === 'webdav' && mode === 'server') {
    const basePath = normalizeRemotePath(input.basePath ?? '/');
    requireValue(typeof input.webdavUsername === 'string', 'INVALID_REQUEST', { details: { field: 'webdavUsername' } });
    requireValue(typeof input.webdavPassword === 'string', 'INVALID_REQUEST', { details: { field: 'webdavPassword' } });
    requireValue(typeof input.serverUsername === 'string' && input.serverUsername.trim().length > 0, 'INVALID_REQUEST', { details: { field: 'serverUsername' } });
    const serverPassword = typeof input.serverPassword === 'string' ? input.serverPassword : '';
    const payload = {
      format: PACKAGE_FORMAT,
      version: PACKAGE_VERSION,
      provider: 'webdav',
      mode: 'server',
      endpoint,
      basePath,
      webdavUsername: input.webdavUsername,
      webdavPassword: input.webdavPassword,
      serverUsername: input.serverUsername.trim(),
      serverPassword,
      presets,
    };
    const salt = randomBytes(SALT_BYTES);
    const iv = randomBytes(IV_BYTES);
    const key = deriveKey(salt);
    const cipher = createCipheriv('aes-256-gcm', key, iv);
    cipher.setAAD(WEBDAV_AAD);
    const ciphertext = Buffer.concat([cipher.update(JSON.stringify(payload), 'utf8'), cipher.final()]);
    const authTag = cipher.getAuthTag();
    const packed = Buffer.concat([salt, iv, authTag, ciphertext]).toString('base64url');
    return {
      encrypted: true,
      extension: '.mfsync',
      text: `${WEBDAV_PREFIX}${packed}`,
    };
  }

  const username = typeof input.username === 'string' ? input.username.trim() : '';
  requireValue(username.length > 0, 'INVALID_REQUEST', { details: { field: 'username' } });
  const password = typeof input.password === 'string' ? input.password : '';
  const payload = {
    format: PACKAGE_FORMAT,
    version: PACKAGE_VERSION,
    provider,
    mode,
    endpoint,
    ...(provider === 'http' ? {} : { basePath: normalizeRemotePath(input.basePath ?? '/') }),
    username,
    password,
    presets,
  };
  return {
    encrypted: false,
    extension: '.mfsync.json',
    text: JSON.stringify(payload, null, 2),
  };
}

export function importConnectPackage(rawInput) {
  let rawText = typeof rawInput === 'string' ? rawInput.trim() : '';
  let parsed = null;
  let encrypted = false;

  if (object(rawInput)) {
    parsed = rawInput;
  } else {
    requireValue(rawText.length > 0, 'INVALID_PACKAGE');
    if (rawText.startsWith(WEBDAV_PREFIX)) {
      encrypted = true;
      const encoded = rawText.slice(WEBDAV_PREFIX.length).trim();
      requireValue(/^[A-Za-z0-9_-]+$/.test(encoded), 'INVALID_PACKAGE');
      const raw = Buffer.from(encoded, 'base64url');
      requireValue(raw.length > SALT_BYTES + IV_BYTES + TAG_BYTES, 'INVALID_PACKAGE');
      const salt = raw.subarray(0, SALT_BYTES);
      const iv = raw.subarray(SALT_BYTES, SALT_BYTES + IV_BYTES);
      const authTag = raw.subarray(SALT_BYTES + IV_BYTES, SALT_BYTES + IV_BYTES + TAG_BYTES);
      const ciphertext = raw.subarray(SALT_BYTES + IV_BYTES + TAG_BYTES);
      try {
        const key = deriveKey(salt);
        const decipher = createDecipheriv('aes-256-gcm', key, iv);
        decipher.setAAD(WEBDAV_AAD);
        decipher.setAuthTag(authTag);
        const plainText = Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString('utf8');
        parsed = JSON.parse(plainText);
      } catch {
        fail('INVALID_PACKAGE', { message: 'Failed to decrypt WebDAV connection package' });
      }
    } else {
      try {
        parsed = JSON.parse(rawText);
      } catch {
        fail('INVALID_PACKAGE', { message: 'Invalid JSON connection package' });
      }
    }
  }

  requireValue(object(parsed), 'INVALID_PACKAGE');
  requireValue(parsed.format === PACKAGE_FORMAT && parsed.version === PACKAGE_VERSION, 'INVALID_PACKAGE');
  requireValue(PROVIDER_ORDER.includes(parsed.provider), 'INVALID_PACKAGE');
  const mode = parsed.mode === 'single' ? 'single' : 'server';
  const endpoint = normalizeEndpoint(parsed.endpoint);
  const presets = normalizePresets(parsed.presets ?? {});

  if (parsed.provider === 'webdav' && mode === 'server') {
    // R1-16: WebDAV server mode MUST arrive via AES-256-GCM encrypted meowfilm-sync-v1: package.
    requireValue(encrypted === true, 'INVALID_PACKAGE', { message: 'WebDAV server connection package must be encrypted' });
    requireValue(typeof parsed.webdavUsername === 'string', 'INVALID_PACKAGE');
    requireValue(typeof parsed.webdavPassword === 'string', 'INVALID_PACKAGE');
    requireValue(typeof parsed.serverUsername === 'string' && parsed.serverUsername.trim().length > 0, 'INVALID_PACKAGE');
    const serverPassword = typeof parsed.serverPassword === 'string' ? parsed.serverPassword : '';
    return {
      provider: 'webdav',
      mode: 'server',
      endpoint,
      basePath: normalizeRemotePath(parsed.basePath ?? '/'),
      username: parsed.webdavUsername,
      password: parsed.webdavPassword,
      serverUsername: parsed.serverUsername.trim(),
      serverPassword,
      credentialsHidden: true,
      needsPasswordInput: serverPassword.length === 0,
      presets,
    };
  }

  requireValue(typeof parsed.username === 'string' && parsed.username.trim().length > 0, 'INVALID_PACKAGE');
  const password = typeof parsed.password === 'string' ? parsed.password : '';
  return {
    provider: parsed.provider,
    mode,
    endpoint,
    basePath: parsed.provider === 'http' ? '' : normalizeRemotePath(parsed.basePath ?? '/'),
    username: parsed.username.trim(),
    password,
    serverUsername: '',
    serverPassword: '',
    credentialsHidden: false,
    needsPasswordInput: password.length === 0,
    presets,
  };
}
