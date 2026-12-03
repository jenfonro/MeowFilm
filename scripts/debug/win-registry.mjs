import { mkdirSync, readFileSync, renameSync, writeFileSync, existsSync, unlinkSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { execFileSync } from 'node:child_process';
import { setTimeout as delay } from 'node:timers/promises';
import { randomUUID } from 'node:crypto';

const directory = join(process.env.MEOWFILM_DEVELOPER_ROOT || 'E:/Developer', 'temp/win-verify-usage');
const file = join(directory, 'sessions.json'), lock = join(directory, 'registry.lock');
const normalize = value => resolve(value).replaceAll('\\', '/').toLowerCase();
const taskRunning = taskName => {
  if (!taskName) return false;
  const escaped = taskName.replaceAll("'", "''");
  try { return execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', '-'], { input: `$n = '${escaped}'\n((Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue).State -eq 'Running')`, encoding: 'utf8', stdio: ['pipe', 'pipe', 'ignore'] }).trim().toLowerCase() === 'true'; } catch { return false; }
};
function pidRunning(pid) {
  if (!(pid > 0)) return false;
  try { return execFileSync('tasklist', ['/FI', `PID eq ${pid}`, '/FO', 'CSV', '/NH'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trimStart().startsWith('"'); } catch { return false; }
}
function entryRunning(entry) { return pidRunning(entry.pid) || taskRunning(entry.taskName); }
function read() { if (!existsSync(file)) return { schemaVersion: 1, sessions: [] }; const value = JSON.parse(readFileSync(file, 'utf8')); return { schemaVersion: 1, sessions: value.sessions ?? [] }; }
async function withLock(callback, timeoutMs = 30000) {
  mkdirSync(directory, { recursive: true }); const deadline = Date.now() + timeoutMs;
  while (true) {
    try { writeFileSync(lock, JSON.stringify({ pid: process.pid, at: Date.now() }), { flag: 'wx' }); break; }
    catch (error) {
      if (error.code !== 'EEXIST') throw error;
      try { const holder = JSON.parse(readFileSync(lock, 'utf8')); if (Date.now() - holder.at > 30000 && !pidRunning(holder.pid)) unlinkSync(lock); } catch {}
      if (Date.now() >= deadline) throw new Error('Timed out acquiring Windows session registry lock');
      await delay(100);
    }
  }
  try { return await callback(); } finally { unlinkSync(lock); }
}
function write(value) { writeFileSync(`${file}.tmp`, JSON.stringify(value, null, 2)); renameSync(`${file}.tmp`, file); }
export async function listWindowsSessions() { return withLock(() => { const value = read(); return { ...value, sessions: value.sessions.map(session => ({ ...session, alive: entryRunning(session) })) }; }); }
export async function claimWindowsSession(options) {
  const runId = options.runId ?? randomUUID();
  const deadline = options.deadline ?? (Date.now() + (options.lockTimeoutMs ?? 300000));
  while (true) {
    const result = await withLock(() => {
      const registry = read();
      const active = registry.sessions.filter(entryRunning);
      const request = { ...options, runId, project: 'meowfilm', workspace: resolve(options.workspace), pid: options.pid ?? process.pid, port: Number(options.port ?? 0), dataRoot: normalize(options.dataRoot), debugDir: normalize(options.debugDir), taskName: options.taskName ?? null, exclusiveDesktop: Boolean(options.exclusiveDesktop), startedAt: new Date().toISOString() };
      const conflicts = active.some(entry => normalize(entry.dataRoot) === request.dataRoot || normalize(entry.debugDir) === request.debugDir || (request.port !== 0 && request.port === entry.port) || (request.exclusiveDesktop && entry.exclusiveDesktop));
      if (conflicts) { registry.sessions = active; write(registry); return null; }
      registry.sessions = [...active, request]; write(registry); return request;
    }, Math.max(1, deadline - Date.now()));
    if (result) return result;
    if (Date.now() >= deadline) throw new Error('Timed out waiting for conflicting Windows debug session');
    await delay(250);
  }
}
export async function updateWindowsSession(runId, patch) { return withLock(() => { const value = read(); const index = value.sessions.findIndex(item => item.runId === runId); if (index < 0) throw new Error(`Unknown runId ${runId}`); value.sessions[index] = { ...value.sessions[index], ...patch }; write(value); return value.sessions[index]; }); }
export async function releaseWindowsSession(runId) { return withLock(() => { const value = read(); value.sessions = value.sessions.filter(item => item.runId !== runId); write(value); }); }
