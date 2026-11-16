import { execFileSync } from 'node:child_process';
import { readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { repairAttachmentCachesInRenderer } from './vendor/office-attachment-cache.mjs';

const [pidText, desktopDir, statusFile] = process.argv.slice(2);
const appPid = Number(pidText);
if (!Number.isSafeInteger(appPid) || appPid < 1 || !desktopDir || !statusFile) {
  throw new Error('Expected the launched app PID, desktop data directory and status file.');
}

function status(state, detail = {}) {
  const temporary = statusFile + '.' + process.pid + '.tmp';
  writeFileSync(temporary, JSON.stringify({ appPid, state, ...detail, time: new Date().toISOString() }));
  renameSync(temporary, statusFile);
}

function localBrowserSocket() {
  const [portText, path] = readFileSync(join(desktopDir, 'DevToolsActivePort'), 'utf8').trim().split(/\r?\n/);
  const port = Number(portText);
  if (!Number.isInteger(port) || port < 1024 || port > 65535 || !/^\/devtools\/browser\/[a-f0-9-]+$/i.test(path)) {
    throw new Error('Invalid local debugger address.');
  }
  // The profile may still contain the previous process's port file.
  const system = process.env.SystemRoot;
  const check = "$ErrorActionPreference='Stop'; $listeners=@(Get-NetTCPConnection -State Listen -LocalPort " + port +
    "); if (!$listeners.Count -or @($listeners | Where-Object { $_.OwningProcess -ne " + appPid +
    " -or $_.LocalAddress -notin @('127.0.0.1','::1') }).Count) { exit 1 }";
  execFileSync(join(system, 'System32/WindowsPowerShell/v1.0/powershell.exe'),
    ['-NoProfile', '-NonInteractive', '-Command', check], { windowsHide: true, stdio: 'ignore', timeout: 6000 });
  return 'ws://127.0.0.1:' + port + path;
}

async function connect() {
  const deadline = Date.now() + 60000;
  while (Date.now() < deadline) {
    process.kill(appPid, 0);
    try {
      const socket = new WebSocket(localBrowserSocket());
      await new Promise((resolve, reject) => {
        const timer = setTimeout(() => { socket.close(); reject(new Error('Connection timed out.')); }, 3000);
        socket.onopen = () => { clearTimeout(timer); resolve(); };
        socket.onerror = () => { clearTimeout(timer); reject(new Error('Connection failed.')); };
      });
      return socket;
    } catch { await delay(800); }
  }
  throw new Error('No loopback debugger belonging to the launched instance.');
}

async function watch(socket) {
  let sequence = 0;
  const replies = new Map();
  const targets = new Set();
  const sessions = new Map();
  const expression = '(' + repairAttachmentCachesInRenderer.toString() + ')("apply")';
  function call(method, params = {}, sessionId) {
    return new Promise((resolve, reject) => {
      const id = ++sequence;
      const timer = setTimeout(() => { replies.delete(id); reject(new Error(method + ' timed out')); }, 5000);
      replies.set(id, message => {
        clearTimeout(timer);
        if (message.error) reject(new Error(message.error.message)); else resolve(message.result);
      });
      socket.send(JSON.stringify({ id, method, params, sessionId }));
    });
  }
  async function apply(sessionId) {
    const page = sessions.get(sessionId);
    if (!page) return;
    const generation = ++page.generation;
    const script = 'location.protocol==="app:" && location.hostname==="-" && location.pathname==="/index.html" ? ' + expression + ' : null';
    let lastError;
    for (let i = 0; i < 90 && sessions.get(sessionId) === page && page.generation === generation; i++) {
      try {
        const result = await call('Runtime.evaluate', { expression: script, returnByValue: true }, sessionId);
        if (result.result?.value?.state === 'active') {
          status('active', { retentionMs: result.result.value.retentionMs, cacheCount: result.result.value.cacheCount });
          return;
        }
        if (result.result?.value === null && !result.exceptionDetails) return;
        lastError = result.exceptionDetails?.text;
      } catch (error) { lastError = error.message; }
      await delay(500);
    }
    if (sessions.get(sessionId) === page && page.generation === generation) {
      status('unavailable', { reason: lastError || 'Codex query cache did not become ready.' });
    }
  }
  async function attach(info) {
    if (info?.type !== 'page' || !/^app:\/\/-\/index\.html(?:[?#]|$)/.test(info.url) || targets.has(info.targetId)) return;
    targets.add(info.targetId);
    try {
      const { sessionId } = await call('Target.attachToTarget', { targetId: info.targetId, flatten: true });
      sessions.set(sessionId, { targetId: info.targetId, generation: 0 });
      await call('Page.enable', {}, sessionId);
      await apply(sessionId);
    } catch (error) {
      targets.delete(info.targetId);
      if (socket.readyState === WebSocket.OPEN) status('unavailable', { reason: error.message });
    }
  }
  socket.onmessage = ({ data }) => {
    const msg = JSON.parse(data);
    if (msg.id) { const resolve = replies.get(msg.id); replies.delete(msg.id); resolve?.(msg); return; }
    if (msg.method === 'Target.targetCreated' || msg.method === 'Target.targetInfoChanged') void attach(msg.params.targetInfo);
    if (msg.method === 'Page.loadEventFired') void apply(msg.sessionId);
    if (msg.method === 'Target.detachedFromTarget') {
      const page = sessions.get(msg.params.sessionId);
      if (page) targets.delete(page.targetId);
      sessions.delete(msg.params.sessionId);
    }
  };
  const closed = new Promise(resolve => socket.addEventListener('close', resolve, { once: true }));
  await call('Target.setDiscoverTargets', { discover: true, filter: [{ type: 'page' }, { exclude: true }] });
  await closed;
  sessions.clear();
}
try {
  status('starting');
  await watch(await connect());
} catch (error) {
  status('unavailable', { reason: error.message });
  process.exitCode = 1;
}

