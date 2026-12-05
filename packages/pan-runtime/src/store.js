import { PanError, requireValue } from './errors.js';
import { object } from './values.js';
import { readOwnerRevision } from '@meowfilm/storage/statements';

const fields = ['cookie', 'username', 'password', 'authorization', 'refreshedAt'];
const columns = ['cookie', 'username', 'password', 'authorization', 'refreshed_at_ms'];
const allowed = { baidu: ['cookie'], quark: ['cookie'], uc: ['cookie'],
  tianyi: ['cookie', 'username', 'password'], yidong: ['authorization', 'refreshedAt'] };
const integer = value => Number.isSafeInteger(value) && value >= 0;
const selectAccounts = 'SELECT provider,account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms FROM pan_accounts WHERE account_revision>0';
const OWNER = 'pan.accounts';
function accounts(rows) {
  return { version: 1, accounts: Object.fromEntries(rows.map(row => [row.provider, {
    revision: row.account_revision, rowRevision: row.row_revision,
    credentials: Object.fromEntries(fields.flatMap((field, index) =>
      row[columns[index]] === null ? [] : [[field, row[columns[index]]]])),
  }])) };
}
const fault = error => error?.code === 'STORAGE_CONFLICT' ? error : new PanError(
  ['STORAGE_CORRUPT', 'CORRUPT_STORAGE', 'STORAGE_SCHEMA'].includes(error?.code) ? 'CORRUPT_STORAGE' :
    error?.code === 'STORAGE_CLOSED' ? 'CLOSED' : 'STORAGE_ERROR');

/** Standalone account owner. App accounts use the native owner's restricted port. */
export class PanStore {
  #database;

  constructor(dataRoot, openDatabase) {
    requireValue(typeof openDatabase === 'function', 'INVALID_REQUEST');
    this.#database = openDatabase(dataRoot);
  }

  async read() {
    try {
      const [revRows, rows] = await this.#database.snapshot([readOwnerRevision(OWNER), { sql: selectAccounts, rows: true, maxRows: 5 }]);
      const ownerRevision = revRows[0]?.revision ?? 0;
      return ownerRevision === 0 ? { version: 1, accounts: {} } : accounts(rows);
    } catch (error) { throw fault(error); }
  }

  async readProviders(providers) {
    requireValue(Array.isArray(providers) && providers.length > 0 && providers.every(provider => Object.hasOwn(allowed, provider)), 'INVALID_REQUEST');
    try {
      const [revRows, rows] = await this.#database.snapshot([readOwnerRevision(OWNER), {
        sql: `SELECT provider,account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms FROM pan_accounts WHERE account_revision>0 AND provider IN (${providers.map(() => '?').join(',')})`,
        params: providers, rows: true, maxRows: providers.length,
      }]);
      const ownerRevision = revRows[0]?.revision ?? 0;
      return ownerRevision === 0 ? { version: 1, accounts: {} } : accounts(rows);
    } catch (error) { throw fault(error); }
  }

  async update(command) {
    requireValue(object(command) && Object.hasOwn(allowed, command.provider) &&
      ['replace', 'refresh'].includes(command.mode) && integer(command.accountRevision) &&
      integer(command.rowRevision) && (command.mode !== 'refresh' || command.accountRevision > 0) && object(command.credentials), 'STORAGE_ERROR');
    const { provider, credentials, accountRevision, rowRevision, mode } = command;
    const values = fields.map(field => allowed[provider].includes(field) ? credentials[field] ?? null : null);
    const next = accountRevision + (mode === 'replace' ? 1 : 0);
    try {
      const [, , rows] = await this.#database.transaction([
        { sql: 'UPDATE pan_accounts SET account_revision=?,row_revision=row_revision+1,' +
            columns.map(key => key + '=?').join(',') + ' WHERE provider=? AND account_revision=? AND row_revision=?',
          params: [next, ...values, provider, accountRevision, rowRevision], expectChanges: 1 },
        { sql: 'INSERT INTO owner_revisions(owner,revision) VALUES(?,1) ON CONFLICT(owner) DO UPDATE SET revision=revision+1', params: [OWNER], expectChanges: 1 },
        { sql: 'SELECT provider,account_revision,row_revision,cookie,username,password,authorization,refreshed_at_ms FROM pan_accounts WHERE provider=?', params: [provider], rows: true, maxRows: 1 },
      ]);
      const record = accounts(rows).accounts[provider];
      const present = (record?.revision ?? 0) > 0;
      return { present, revision: present ? record.revision : 0, rowRevision: record?.rowRevision ?? 0, credentials: present ? record.credentials : {} };
    } catch (error) { throw fault(error); }
  }

  close() { return this.#database.close(); }
}
