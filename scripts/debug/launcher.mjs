import { cpSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { createHash, randomUUID } from 'node:crypto';
import { DatabaseSync, backup } from 'node:sqlite';
import { spawn, spawnSync } from 'node:child_process';
import { claimWindowsSession, releaseWindowsSession, updateWindowsSession } from './win-registry.mjs';
import { claimSimulator, ensureAppInstalled, ensureBooted, releaseSimulator, terminateApp } from './ios-sim-pool.mjs';
import { importSettings } from './modules/settings-transfer.mjs';

const workspace = resolve(dirname(fileURLToPath(import.meta.url)), '../..');
const wait = ms => new Promise(resolvePromise => setTimeout(resolvePromise, ms));
function command(file, args, { input } = {}) { const result = spawnSync(file, args, { input, encoding: 'utf8', stdio: input === undefined ? ['ignore', 'pipe', 'pipe'] : ['pipe', 'pipe', 'pipe'] }); if (result.status !== 0) throw new Error(result.stderr || `${file} failed (${result.status})`); return result.stdout.trim(); }
function hash(path) { return createHash('sha256').update(readFileSync(path)).digest('hex'); }
async function seed(src, dst) {
  const srcDb = join(src, 'storage-v1/meowfilm-data.sqlite3');
  if (existsSync(srcDb)) { const dstDb = join(dst, 'storage-v1/meowfilm-data.sqlite3'); mkdirSync(dirname(dstDb), { recursive: true }); const db = new DatabaseSync(srcDb, { readOnly: true }); try { await backup(db, dstDb); } finally { db.close(); } }
  const sourceCat = join(src, 'cat');
  if (!existsSync(sourceCat)) return;
  function copyTree(from, to) {
    const info = lstatSync(from); if (info.isSymbolicLink()) return;
    if (info.isDirectory()) { mkdirSync(to, { recursive: true }); for (const name of readdirSync(from)) copyTree(join(from, name), join(to, name)); }
    else if (info.isFile()) { mkdirSync(dirname(to), { recursive: true }); cpSync(from, to); }
  }
  copyTree(sourceCat, join(dst, 'cat'));
}
async function seedFromArgument(target, source, dataRoot, iosContainer) {
  if (!source) return;
  const src = source === 'default' ? target === 'windows' ? join(process.env.LOCALAPPDATA ?? '', 'meowfilm/aggregate') : join(iosContainer, 'Library/Application Support/meowfilm') : resolve(source);
  await seed(src, dataRoot);
}
function metadata(appPath, metadataPath) {
  if (!appPath) return JSON.parse(readFileSync(metadataPath, 'utf8'));
  const app = resolve(appPath); const plist = command('plutil', ['-convert', 'json', '-o', '-', join(app, 'Info.plist')]); const info = JSON.parse(plist); const executableName = info.CFBundleExecutable;
  return { app, bundleId: info.CFBundleIdentifier, executableName, binarySha256: hash(join(app, executableName)) };
}
async function waitReady({ debugDir, previousSessionId, timeoutMs, onSession, noWaitRuntime }) {
  const deadline = Date.now() + timeoutMs; let session;
  while (Date.now() < deadline) {
    try { session = JSON.parse(readFileSync(join(debugDir, 'active-session.json'), 'utf8')); } catch {}
    if (session?.status === 'running' && session.sessionId && session.sessionId !== previousSessionId) break;
    await wait(150);
  }
  if (!session || session.status !== 'running' || !session.sessionId || session.sessionId === previousSessionId) throw new Error('Timed out waiting for a new running debug session');
  await onSession?.(session);
  const endpoint = session.controlUrl.replace(/\/+$/, '');
  while (Date.now() < deadline) {
    try {
      const headers = session?.sessionToken ? { 'X-Meow-Debug-Token': session.sessionToken } : {};
      const healthResponse = await fetch(`${endpoint}/debug/v1/health`, { headers }), health = (await healthResponse.json()).data;
      const stateResponse = await fetch(`${endpoint}/debug/v1/ui/state`, { headers }), state = (await stateResponse.json()).data;
      if (health?.windowReady === true && (noWaitRuntime || health.runtimeConnected === true) && state?.target && state.target !== 'unknown') return { session, health, state, endpoint };
    } catch {}
    await wait(200);
  }
  throw new Error('Timed out waiting for debug UI and runtime readiness');
}
function ps(script) { return command('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', '-'], { input: script }); }
function windowsSessionId() { return Number(ps('(Get-Process -Id $PID).SessionId')); }
async function cleanupWindows({ pid, taskName, runId }) {
  if (pid > 0) { try { command('taskkill.exe', ['/PID', String(pid), '/T', '/F']); } catch {} }
  if (taskName) { try { const escaped=taskName.replaceAll("'", "''"); ps(`$n = '${escaped}'\nStop-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue\nUnregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue`); } catch {} }
  if (runId) await releaseWindowsSession(runId);
}
export async function launch({ target, options = {} }) {
  const runId = options.runId ?? randomUUID(); const root = process.env.MEOWFILM_DEVELOPER_ROOT || (process.platform === 'win32' ? 'E:/Developer' : join(homedir(), 'Developer'));
  const base = join(root, 'temp/meowfilm-debug', runId); const isolated = (options.dataMode ?? 'isolated') === 'isolated';
  const dataRoot = options.dataRoot ? resolve(options.dataRoot) : isolated ? join(base, 'data') : target === 'windows' ? join(process.env.LOCALAPPDATA ?? '', 'meowfilm/aggregate') : null;
  const debugDir = options.debugDir ? resolve(options.debugDir) : isolated ? join(base, 'debug') : target === 'windows' ? join(process.env.LOCALAPPDATA ?? '', 'meowfilm/aggregate-debug') : null;
  if (isolated) { mkdirSync(dataRoot, { recursive: true }); mkdirSync(debugDir, { recursive: true }); }
  const timeoutMs = Number(options.readyTimeout ?? 45000); const port = Number(options.port ?? 0); let pid, taskName, executionId, udid, windowsEntry;
  if (target === 'windows') {
    const exePath = resolve(options.exe ?? join(workspace, 'build/windows/meowfilm.exe'));
    if (!existsSync(exePath)) throw new Error(`Windows executable not found: ${exePath}`);
    if (!options.exe) JSON.parse(readFileSync(join(workspace, 'build/windows/build-result.json'), 'utf8'));
    const registryData = dataRoot; const registryDebug = debugDir;
    windowsEntry = await claimWindowsSession({ runId, workspace, dataRoot: registryData, debugDir: registryDebug, port, exclusiveDesktop: Boolean(options.exclusiveDesktop), lockTimeoutMs: options.lockTimeout });
    try {
      if (!debugDir) throw new Error('Windows default debug directory could not be resolved');
      const previous = existsSync(join(debugDir, 'active-session.json')) ? JSON.parse(readFileSync(join(debugDir, 'active-session.json'), 'utf8')).sessionId : null;
      if (options.seedFrom) await seedFromArgument(target, options.seedFrom, dataRoot, null);
      const launchArgs = ['--debug', '--debug-dir', debugDir, '--data-root', dataRoot, ...(port > 0 ? ['--debug-port', String(port)] : [])];
      const mode = options.launchMode ?? (windowsSessionId() === 0 ? 'task' : 'direct');
      if (mode === 'task') {
        taskName = `MeowFilmDebug-${runId}`;
        const argument = launchArgs.map(arg => `"${arg.replaceAll('"', '\\"')}"`).join(' ');
        ps(`$exe = '${exePath.replaceAll("'", "''")}'\n$action = New-ScheduledTaskAction -Execute $exe -Argument '${argument.replaceAll("'", "''")}'\n$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited\nRegister-ScheduledTask -TaskName '${taskName}' -Action $action -Principal $principal -Force | Out-Null\nStart-ScheduledTask -TaskName '${taskName}'`);
      } else {
        const child = spawn(exePath, launchArgs, { detached: true, stdio: 'ignore', windowsHide: false }); child.unref();
      }
      const ready = await waitReady({ debugDir, previousSessionId: previous, timeoutMs, noWaitRuntime: Boolean(options.noWaitRuntime), onSession: async session => { pid = session.pid; await updateWindowsSession(runId, { pid, port: session.port, taskName: mode === 'task' ? taskName : null }); } });
      if (options.seedSettings) await importSettings({ endpoint: ready.endpoint, source: options.seedSettings, token: ready.session.sessionToken });
      return { target, runId, pid, port: ready.session.port, taskName: mode === 'task' ? taskName : null, dataRoot, debugDir, sessionId: ready.session.sessionId, endpoint: ready.endpoint, sessionToken: ready.session.sessionToken ?? null, tempDir: isolated ? base : null };
    } catch (error) { try { await cleanupWindows({ pid, taskName, runId }); } catch {} throw error; }
  }
  if (target === 'ios-sim') {
    const metadataPath = options.metadataPath ?? join(workspace, 'tmp/verify-native/simulator-build.json'); const app = metadata(options.app, metadataPath);
    executionId = options.executionId ?? randomUUID();
    let claimed = false;
    try {
      const claim = await claimSimulator({ executionId, udid: options.udid, purpose: { project: 'meowfilm', workspace, bundleId: app.bundleId, appPath: app.app, binarySha256: app.binarySha256 }, timeoutMs: options.lockTimeout }); udid = claim.udid; claimed = true;
      ensureBooted(udid); ensureAppInstalled(udid, { appPath: app.app, bundleId: app.bundleId, executableName: app.executableName, binarySha256: app.binarySha256, forceInstall: Boolean(options.forceInstall) });
      const container = command('xcrun', ['simctl', 'get_app_container', udid, app.bundleId, 'data']);
      if (!isolated) {
        const defaultSource = join(container, 'Library/Application Support/meowfilm'); const defaultDebug = join(container, 'Library/Application Support/meowfilm-debug');
        if (options.resetAppData) { for (const path of [defaultSource, join(container, 'Documents')]) if (existsSync(path)) for (const name of readdirSync(path)) rmSync(join(path, name), { recursive: true, force: true }); }
      }
      if (options.seedFrom) await seedFromArgument(target, options.seedFrom, isolated ? dataRoot : join(container, 'Library/Application Support/meowfilm'), container);
      const launchDataRoot = isolated ? dataRoot : undefined, launchDebugDir = isolated ? debugDir : join(container, 'Library/Application Support/meowfilm-debug');
      const previous = existsSync(join(launchDebugDir, 'active-session.json')) ? JSON.parse(readFileSync(join(launchDebugDir, 'active-session.json'), 'utf8')).sessionId : null;
      const launchArgs = ['simctl', 'launch', '--terminate-running-process', udid, app.bundleId, '--debug', ...(isolated ? ['--debug-dir', launchDebugDir, '--data-root', launchDataRoot] : []), ...(port > 0 ? ['--debug-port', String(port)] : [])];
      command('xcrun', launchArgs);
      const ready = await waitReady({ debugDir: launchDebugDir, previousSessionId: previous, timeoutMs, noWaitRuntime: Boolean(options.noWaitRuntime) });
      if (options.seedSettings) await importSettings({ endpoint: ready.endpoint, source: options.seedSettings, token: ready.session.sessionToken });
      return { target, runId, executionId, udid, port: ready.session.port, dataRoot: launchDataRoot, debugDir: launchDebugDir, sessionId: ready.session.sessionId, endpoint: ready.endpoint, sessionToken: ready.session.sessionToken ?? null, tempDir: isolated ? base : null };
    } catch (error) { if (claimed) { try { terminateApp(udid, app.bundleId); } catch {} try { releaseSimulator(executionId); } catch {} } throw error; }
  }
  throw new Error(`Unsupported target: ${target}`);
}
