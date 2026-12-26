// Live-join benchmark for SecondScreen (10wh live-join anchor fix).
//
// Measures new viewers joining an ALREADY-LIVE stream on a static screen (plus
// motion, dropped-connection overlap, many viewers, throttled network, CPU-throttled
// old device, raw burst timing, and first-viewer/tap/motion regressions).
//
// Usage:
//   node bench/live-join-bench.mjs --binary .build/release/SecondScreen \
//        --mode all --tag after --out bench/results/10wh-live-join-after.json
//   node bench/live-join-bench.mjs --mode static,raw,motion --binary <main binary>
//
// Each scenario launches its own headless host on unique ports (default 19787/19788)
// with a unique log file/profile dir, and cleans up the host, headless Edge, cursor
// helper, profiles, and virtual display in finally/process-exit handlers.
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { RawClient, sleep } from './live-join-ws.mjs';

const ROOT = new URL('..', import.meta.url).pathname;
const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';

const argv = process.argv.slice(2);
function opt(name, fallback) {
    const i = argv.indexOf('--' + name);
    return i >= 0 && i + 1 < argv.length ? argv[i + 1] : fallback;
}
const hasFlag = (name) => argv.includes('--' + name);

const binary = path.resolve(opt('binary', path.join(ROOT, '.build/release/SecondScreen')));
const modeArg = opt('mode', 'static');
const ALL_MODES = [
    'static', 'raw', 'raw-forced', 'raw-forced-browser', 'motion', 'motion-regression',
    'dropped', 'many', 'throttle', 'old-device', 'first-viewer',
];
const modes = modeArg === 'all' ? ALL_MODES : modeArg.split(',').map((s) => s.trim()).filter(Boolean);
for (const m of modes) {
    if (!ALL_MODES.includes(m)) {
        console.error(`unknown mode "${m}" (choose from ${ALL_MODES.join(', ')} or all)`);
        process.exit(2);
    }
}

const HTTP_PORT = Number(opt('http-port', '19787'));
const WS_PORT = Number(opt('ws-port', '19788'));
const CODE = opt('code', '123456');
const WAIT_MS = Number(opt('wait-ms', '9000'));
const THROTTLE_WAIT_MS = Number(opt('throttle-wait-ms', '12000'));
const SETTLE_MS = Number(opt('settle-ms', '4000'));
const TAG = opt('tag', `pid${process.pid}`);
const PROFILE_ROOT = opt('profile-root', `/tmp/secondscreen-livejoin-${TAG}-${process.pid}`);
const LOG_DIR = opt('log-dir', '/tmp');
const jsonOut = opt('out', path.join(ROOT, `bench/results/10wh-live-join-${TAG}.json`));
const THROTTLE_MBPS = Number(opt('throttle-mbps', '1'));
const THROTTLE_LATENCY_MS = Number(opt('throttle-latency-ms', '150'));
const CPU_THROTTLE = Number(opt('cpu-throttle', '6'));
const MANY_VIEWERS = Number(opt('many-viewers', '20'));

const readLog = (file) => { try { return fs.readFileSync(file, 'utf8'); } catch { return ''; } };

// ───────────── cleanup registry ─────────────
const cleanupFns = new Set();
function registerCleanup(fn) {
    cleanupFns.add(fn);
    return () => cleanupFns.delete(fn);
}
function killProcessGroup(pid, signal) {
    if (!pid) return;
    try { process.kill(-pid, signal); } catch { try { process.kill(pid, signal); } catch {} }
}
function runCleanupSync() {
    for (const fn of [...cleanupFns]) {
        try { fn(); } catch {}
    }
    cleanupFns.clear();
}
process.on('exit', runCleanupSync);
process.on('SIGINT', () => { runCleanupSync(); process.exit(130); });
process.on('SIGTERM', () => { runCleanupSync(); process.exit(143); });

// ───────────── small helpers ─────────────
async function freePort() {
    return await new Promise((resolve, reject) => {
        const srv = net.createServer();
        srv.on('error', reject);
        srv.listen(0, '127.0.0.1', () => {
            const p = srv.address().port;
            srv.close(() => resolve(p));
        });
    });
}
function psSnapshot() {
    const out = execSync('ps -axo pid=,ppid=,%cpu=,rss=,comm=', { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    const procs = [];
    for (const line of out.split('\n')) {
        const m = line.trim().match(/^(\d+)\s+(\d+)\s+([\d.]+)\s+(\d+)\s+(.+)$/);
        if (!m) continue;
        procs.push({ pid: +m[1], ppid: +m[2], cpu: +m[3], rss: +m[4] / 1024, comm: m[5] });
    }
    return procs;
}
function summarize(values) {
    const v = values.filter((x) => typeof x === 'number' && Number.isFinite(x)).sort((a, b) => a - b);
    if (!v.length) return null;
    const mean = v.reduce((a, b) => a + b, 0) / v.length;
    const median = v.length % 2 ? v[(v.length - 1) / 2] : (v[v.length / 2 - 1] + v[v.length / 2]) / 2;
    return {
        n: v.length,
        mean: +mean.toFixed(2),
        median: +median.toFixed(2),
        min: +v[0].toFixed(2),
        max: +v[v.length - 1].toFixed(2),
    };
}
async function sampleHost(pid, durationMs = 2000, intervalMs = 250) {
    const samples = [];
    const start = performance.now();
    while (performance.now() - start < durationMs) {
        const procs = psSnapshot();
        const host = procs.find((p) => p.pid === pid);
        if (host) {
            samples.push({
                t: +((performance.now() - start) / 1000).toFixed(2),
                cpu: host.cpu,
                rssMB: +host.rss.toFixed(1),
            });
        }
        await sleep(intervalMs);
    }
    return {
        samples,
        hostCpuPercent: summarize(samples.map((s) => s.cpu)),
        hostRssMB: summarize(samples.map((s) => s.rssMB)),
    };
}
async function healthz() {
    try {
        const res = await fetch(`http://127.0.0.1:${HTTP_PORT}/healthz`, { signal: AbortSignal.timeout(800) });
        if (!res.ok) return null;
        return (await res.text()).trim();
    } catch { return null; }
}
async function waitLogLine(file, pred, timeoutMs) {
    const deadline = performance.now() + timeoutMs;
    while (performance.now() < deadline) {
        const text = readLog(file);
        if (pred(text)) return text;
        await sleep(40);
    }
    return null;
}
function hostLogSummary(logPath, maxLines = 18) {
    const text = readLog(logPath);
    const lines = text.split('\n').filter((l) => /client active|client left|warm anchor cached|live mode|requesting|waiting for keyframe|falling back/.test(l));
    return { path: logPath, lines: lines.slice(-maxLines) };
}

// ───────────── host lifecycle ─────────────
async function startHost(scenario) {
    const logPath = path.join(LOG_DIR, `secondscreen-${TAG}-${scenario}-${process.pid}.log`);
    try { fs.unlinkSync(logPath); } catch {}
    if (execSync('pgrep -x SecondScreen || true', { encoding: 'utf8' }).trim()) {
        throw new Error('another SecondScreen instance is running; refusing to run live benchmark');
    }
    const child = spawn(binary, [
        '--access-code', CODE,
        '--http-port', String(HTTP_PORT),
        '--ws-port', String(WS_PORT),
        '--name', 'LiveJoinProbe',
        '--no-arrange', '--no-auto-size',
        '--width', '1194', '--height', '834', '--scale', '2',
    ], {
        env: {
            ...process.env,
            SECONDSCREEN_NO_UI: '1',
            SECONDSCREEN_LOG: logPath,
            SECONDSCREEN_VIRTUAL_SERIAL: '17',
        },
        stdio: ['ignore', 'ignore', 'ignore'],
        detached: true,
    });
    const host = { child, pid: child.pid, logPath, exited: false, stopped: false };
    child.on('exit', () => { host.exited = true; });
    const unregister = registerCleanup(() => killProcessGroup(host.pid, 'SIGKILL'));
    const deadline = performance.now() + 15000;
    let healthy = false;
    while (performance.now() < deadline) {
        if (host.exited) throw new Error(`host exited early: ${readLog(logPath).slice(-1200)}`);
        if (!healthy) {
            const h = await healthz();
            if (h === 'ok 1194x834@2' && readLog(logPath).includes('capture running')) healthy = true;
        }
        if (healthy) {
            const text = readLog(logPath);
            if (text.includes('warm anchor cached')) break;
        }
        await sleep(40);
    }
    if (!healthy) throw new Error(`host not healthy: ${readLog(logPath).slice(-1200)}`);
    if (!readLog(logPath).includes('warm anchor cached')) {
        throw new Error(`host never cached a warm anchor: ${readLog(logPath).slice(-1200)}`);
    }
    // Let the newly attached virtual display finish its initial rendering/animation
    // so viewer A joins a genuinely static screen (matches the steady-state case).
    await sleep(SETTLE_MS);
    host.unregister = unregister;
    host.stop = async () => {
        if (host.stopped) return;
        host.stopped = true;
        killProcessGroup(host.pid, 'SIGTERM');
        const end = Date.now() + 2500;
        while (!host.exited && Date.now() < end) await sleep(25);
        if (!host.exited) killProcessGroup(host.pid, 'SIGKILL');
        unregister();
        await sleep(180);
    };
    return host;
}

// ───────────── cursor helper ─────────────
function startCursor(seconds, label = 'cursor') {
    const child = spawn('swift', [path.join(ROOT, 'bench/cursor-activity.swift'), String(seconds)], {
        stdio: ['ignore', 'ignore', 'pipe'],
        detached: true,
    });
    let stderr = '';
    child.stderr.on('data', (d) => { stderr += d.toString(); });
    const proc = {
        child, pid: child.pid, exited: false, stderr: () => stderr,
        wait: () => new Promise((resolve) => {
            if (proc.exited) return resolve();
            child.on('exit', () => resolve());
        }),
        stop: () => {
            if (!proc.exited) killProcessGroup(child.pid, 'SIGKILL');
        },
    };
    child.on('exit', () => { proc.exited = true; });
    const unregister = registerCleanup(() => killProcessGroup(child.pid, 'SIGKILL'));
    proc.stop = async () => {
        if (!proc.exited) killProcessGroup(child.pid, 'SIGTERM');
        const deadline = Date.now() + 1200;
        while (!proc.exited && Date.now() < deadline) await sleep(20);
        if (!proc.exited) killProcessGroup(child.pid, 'SIGKILL');
        unregister();
        await sleep(60);
    };
    return proc;
}

// ───────────── headless Edge + CDP ─────────────
const INSTRUMENT_JS = String.raw`
(() => {
  const lj = window.__lj = {
    frames: [], logs: [], errors: [], sockets: [],
    joinAt: null, passiveJoinAt: null, activateAt: null, clickAt: null,
    playingAt: null, overlayHiddenAt: null,
  };
  const origLog = console.log;
  console.log = function(...args) {
    try {
      const text = args.map((a) => (typeof a === 'string' ? a : String(a))).join(' ');
      if (lj.logs.length < 400) lj.logs.push({ at: performance.now(), text });
    } catch (_) {}
    return origLog.apply(this, args);
  };
  const OrigWS = window.WebSocket;
  if (OrigWS) {
    const origSend = OrigWS.prototype.send;
    OrigWS.prototype.send = function(data) {
      try {
        if (typeof data === 'string') {
          const obj = JSON.parse(data);
          if (obj && obj.type === 'join') {
            if (obj.passive) {
              if (lj.passiveJoinAt == null) lj.passiveJoinAt = performance.now();
            } else if (lj.joinAt == null) {
              lj.joinAt = performance.now();
            }
          } else if (obj && obj.type === 'activate') {
            if (lj.activateAt == null) lj.activateAt = performance.now();
          }
        }
      } catch (_) {}
      return origSend.call(this, data);
    };
    function PatchedWS(...args) {
      const socket = new OrigWS(...args);
      try { lj.sockets.push(socket); } catch (_) {}
      return socket;
    }
    PatchedWS.prototype = OrigWS.prototype;
    try {
      Object.defineProperty(PatchedWS, 'CONNECTING', { value: OrigWS.CONNECTING });
      Object.defineProperty(PatchedWS, 'OPEN', { value: OrigWS.OPEN });
      Object.defineProperty(PatchedWS, 'CLOSING', { value: OrigWS.CLOSING });
      Object.defineProperty(PatchedWS, 'CLOSED', { value: OrigWS.CLOSED });
    } catch (_) {}
    window.WebSocket = PatchedWS;
  }
  function firstAfter(t) {
    if (t == null) return null;
    for (const f of lj.frames) if (f.at >= t) return f;
    return null;
  }
  function videoSnapshot() {
    const v = document.getElementById('screen');
    if (!v) return null;
    const b = [];
    for (let i = 0; i < v.buffered.length; i++) {
      b.push([+v.buffered.start(i).toFixed(4), +v.buffered.end(i).toFixed(4)]);
    }
    return {
      ct: +v.currentTime.toFixed(4),
      rs: v.readyState,
      paused: v.paused,
      vw: v.videoWidth,
      vh: v.videoHeight,
      buffered: b,
      error: v.error ? { code: v.error.code, message: v.error.message } : null,
      stats: (document.getElementById('stats') || {}).textContent || '',
    };
  }
  window.__ljState = function() {
    const firstJoin = lj.joinAt != null ? firstAfter(lj.joinAt) : null;
    const firstActivate = lj.activateAt != null ? firstAfter(lj.activateAt) : null;
    const firstClick = lj.clickAt != null ? firstAfter(lj.clickAt) : null;
    const last = lj.frames.length ? lj.frames[lj.frames.length - 1] : null;
    const overlay = document.getElementById('overlay');
    return {
      joinAt: lj.joinAt,
      passiveJoinAt: lj.passiveJoinAt,
      activateAt: lj.activateAt,
      clickAt: lj.clickAt,
      playingAt: lj.playingAt,
      overlayHiddenAt: lj.overlayHiddenAt,
      overlayHidden: overlay ? overlay.classList.contains('hidden') : null,
      frameCount: lj.frames.length,
      firstFrameAt: lj.frames.length ? lj.frames[0].at : null,
      firstAfterJoinAt: firstJoin ? firstJoin.at : null,
      firstAfterJoinMediaTime: firstJoin ? firstJoin.mediaTime : null,
      firstAfterActivateAt: firstActivate ? firstActivate.at : null,
      firstAfterClickAt: firstClick ? firstClick.at : null,
      lastFrameAt: last ? last.at : null,
      lastMediaTime: last ? last.mediaTime : null,
      presentedFrames: last ? last.presentedFrames : 0,
      errors: lj.errors.slice(),
      sockets: lj.sockets.map((s) => s.readyState),
      video: videoSnapshot(),
    };
  };
  window.__ljDetail = function() {
    const s = window.__ljState();
    s.firstFrames = lj.frames.slice(0, 10).map((f) => ({
      at: +f.at.toFixed(1), mediaTime: f.mediaTime, presentedFrames: f.presentedFrames,
    }));
    s.logs = lj.logs.slice(-80);
    return s;
  };
  document.addEventListener('DOMContentLoaded', () => {
    const v = document.getElementById('screen');
    if (v) {
      if (typeof v.requestVideoFrameCallback === 'function') {
        const onFrame = (now, meta) => {
          if (lj.frames.length < 5000) lj.frames.push({ at: now, mediaTime: meta.mediaTime, presentedFrames: meta.presentedFrames });
          v.requestVideoFrameCallback(onFrame);
        };
        v.requestVideoFrameCallback(onFrame);
      }
      v.addEventListener('playing', () => { if (lj.playingAt == null) lj.playingAt = performance.now(); });
      v.addEventListener('error', () => { lj.errors.push('video error ' + (v.error ? v.error.code : '?')); });
    }
    const overlay = document.getElementById('overlay');
    if (overlay) {
      const check = () => {
        if (overlay.classList.contains('hidden') && lj.overlayHiddenAt == null) lj.overlayHiddenAt = performance.now();
      };
      new MutationObserver(check).observe(overlay, { attributes: true, attributeFilter: ['class'] });
      check();
    }
  });
  window.addEventListener('error', (e) => lj.errors.push(String(e.message)));
  window.addEventListener('unhandledrejection', (e) => lj.errors.push('unhandledrejection ' + String(e.reason)));
})();
`;

class CDP {
    constructor(ws) {
        this.ws = ws;
        this.nextId = 0;
        this.pending = new Map();
        this.eventHandlers = [];
        ws.onmessage = (ev) => {
            const msg = JSON.parse(ev.data);
            if (msg.id && this.pending.has(msg.id)) {
                const { resolve, reject } = this.pending.get(msg.id);
                this.pending.delete(msg.id);
                msg.error ? reject(new Error(JSON.stringify(msg.error))) : resolve(msg.result);
            } else if (msg.method) {
                for (const h of this.eventHandlers) { try { h(msg); } catch {} }
            }
        };
    }
    static connect(wsUrl) {
        return new Promise((resolve, reject) => {
            const ws = new WebSocket(wsUrl);
            ws.onopen = () => resolve(new CDP(ws));
            ws.onerror = () => reject(new Error('CDP websocket failed'));
        });
    }
    onEvent(handler) { this.eventHandlers.push(handler); }
    send(method, params = {}) {
        return new Promise((resolve, reject) => {
            const id = ++this.nextId;
            this.pending.set(id, { resolve, reject });
            this.ws.send(JSON.stringify({ id, method, params }));
        });
    }
    close() { try { this.ws.close(); } catch {} }
}

class EdgePage {
    constructor(label, { throttle = null, cpuThrottle = null } = {}) {
        this.label = label;
        this.throttle = throttle;
        this.cpuThrottle = cpuThrottle;
        this.consoleErrors = [];
        this.exited = false;
        this.profile = null;
        this.cdp = null;
        this.child = null;
    }

    async start() {
        this.cdpPort = await freePort();
        this.profile = path.join(PROFILE_ROOT, `${this.label}-${this.cdpPort}`);
        fs.rmSync(this.profile, { recursive: true, force: true });
        this.child = spawn(EDGE, [
            '--headless=new',
            `--remote-debugging-port=${this.cdpPort}`,
            `--user-data-dir=${this.profile}`,
            '--no-first-run', '--no-default-browser-check',
            '--autoplay-policy=no-user-gesture-required',
            '--window-size=1194,834', '--hide-scrollbars', '--mute-audio',
            '--disable-background-timer-throttling',
            'about:blank',
        ], { stdio: ['ignore', 'ignore', 'pipe'], detached: true });
        this.stderr = '';
        this.child.stderr.on('data', (d) => { if (this.stderr.length < 4000) this.stderr += d.toString(); });
        this.child.on('exit', () => { this.exited = true; });
        this.unregister = registerCleanup(() => {
            killProcessGroup(this.child?.pid, 'SIGKILL');
            try { fs.rmSync(this.profile, { recursive: true, force: true }); } catch {}
        });
        const deadline = performance.now() + 9000;
        let target = null;
        while (performance.now() < deadline) {
            try {
                const list = await (await fetch(`http://127.0.0.1:${this.cdpPort}/json`, { signal: AbortSignal.timeout(700) })).json();
                target = list.find((t) => t.type === 'page');
                if (target) break;
            } catch {}
            await sleep(40);
        }
        if (!target) throw new Error(`no CDP page target; stderr=${this.stderr.slice(-800)}`);
        this.cdp = await CDP.connect(target.webSocketDebuggerUrl);
        this.cdp.onEvent((msg) => {
            if (msg.method === 'Runtime.exceptionThrown') {
                this.consoleErrors.push(msg.params.exceptionDetails.text + ' ' +
                    (msg.params.exceptionDetails.exception?.description || ''));
            } else if (msg.method === 'Runtime.consoleAPICalled' && msg.params.type === 'error') {
                this.consoleErrors.push(msg.params.args.map((a) => a.value ?? a.description).join(' '));
            }
        });
        await this.cdp.send('Runtime.enable');
        await this.cdp.send('Page.enable');
        try { await this.cdp.send('Network.enable'); } catch {}
        await this.cdp.send('Page.addScriptToEvaluateOnNewDocument', { source: INSTRUMENT_JS });
        if (this.throttle) {
            await this.cdp.send('Network.emulateNetworkConditions', {
                offline: false,
                latency: this.throttle.latencyMs,
                downloadThroughput: this.throttle.downloadBytesPerSec,
                uploadThroughput: this.throttle.uploadBytesPerSec,
                connectionType: 'cellular3g',
            });
        }
        if (this.cpuThrottle) {
            await this.cdp.send('Emulation.setCPUThrottlingRate', { rate: this.cpuThrottle });
        }
        return this;
    }

    async evalValue(expression, awaitPromise = false) {
        try {
            const res = await this.cdp.send('Runtime.evaluate', {
                expression, returnByValue: true, awaitPromise,
            });
            if (res.exceptionDetails) return undefined;
            return res.result?.value;
        } catch { return undefined; }
    }

    async navigate(url) {
        await this.cdp.send('Page.navigate', { url });
        // Wait until the new document's instrumentation exists.
        const deadline = performance.now() + 8000;
        while (performance.now() < deadline) {
            const ready = await this.evalValue(`typeof window.__ljState === 'function'`);
            if (ready === true) return;
            await sleep(15);
        }
        throw new Error(`page instrumentation never loaded: ${this.stderr.slice(-800)}`);
    }

    async state() {
        const raw = await this.evalValue('JSON.stringify(window.__ljState())');
        if (!raw) return null;
        try { return JSON.parse(raw); } catch { return null; }
    }

    async detail() {
        const raw = await this.evalValue('JSON.stringify(window.__ljDetail())');
        if (!raw) return null;
        try { return JSON.parse(raw); } catch { return null; }
    }

    async waitFor(pred, timeoutMs, intervalMs = 15) {
        const deadline = performance.now() + timeoutMs;
        let last = null;
        while (performance.now() < deadline) {
            const s = await this.state();
            if (s) last = s;
            if (s && pred(s)) return s;
            await sleep(intervalMs);
        }
        return last;
    }

    async measureActiveJoin(waitMs, { postMs = 250 } = {}) {
        // Wait for the page's active join message, then time the first presented frame.
        let s = await this.waitFor((x) => x.joinAt != null, 10000, 10);
        if (!s || s.joinAt == null) {
            return { timedOut: true, error: 'active join never sent', final: await this.detail() };
        }
        const joinedAtNodeMs = performance.now();
        const joinAt = s.joinAt;
        const deadline = performance.now() + waitMs;
        let presentedAtState = null;
        while (performance.now() < deadline) {
            s = await this.state();
            if (s && s.firstAfterJoinAt != null) { presentedAtState = s; break; }
            await sleep(8);
        }
        const timedOut = !presentedAtState;
        if (!timedOut && postMs > 0) await sleep(postMs);
        const final = await this.detail() || presentedAtState || s;
        const joinToFirst = presentedAtState
            ? +(presentedAtState.firstAfterJoinAt - joinAt).toFixed(1)
            : null;
        return {
            joined: true,
            joinAt: +joinAt.toFixed(1),
            joinedAtNodeMs: +joinedAtNodeMs.toFixed(1),
            pageLoadToJoinMs: +joinAt.toFixed(1),
            joinToFirstPresentedMs: joinToFirst,
            joinToPlayingMs: final.playingAt != null ? +(final.playingAt - joinAt).toFixed(1) : null,
            joinToOverlayHiddenMs: final.overlayHiddenAt != null ? +(final.overlayHiddenAt - joinAt).toFixed(1) : null,
            firstPresentedMediaTime: presentedAtState ? presentedAtState.firstAfterJoinMediaTime : null,
            presentedFrameCount: final.frameCount,
            firstFrames: final.firstFrames,
            timedOut,
            atPresented: presentedAtState ? {
                frameCount: presentedAtState.frameCount,
                video: presentedAtState.video,
                errors: presentedAtState.errors,
            } : null,
            final: compactFinal(final),
            consoleErrors: this.consoleErrors.slice(),
        };
    }

    async stop() {
        this.cdp?.close();
        if (this.child && !this.exited) killProcessGroup(this.child.pid, 'SIGTERM');
        const deadline = Date.now() + 800;
        while (!this.exited && Date.now() < deadline) await sleep(25);
        if (!this.exited) killProcessGroup(this.child?.pid, 'SIGKILL');
        this.unregister?.();
        await sleep(80);
        try { fs.rmSync(this.profile, { recursive: true, force: true }); } catch {}
    }
}

function compactFinal(s) {
    if (!s) return null;
    return {
        joinAt: s.joinAt != null ? +s.joinAt.toFixed(1) : null,
        passiveJoinAt: s.passiveJoinAt != null ? +s.passiveJoinAt.toFixed(1) : null,
        activateAt: s.activateAt != null ? +s.activateAt.toFixed(1) : null,
        playingAt: s.playingAt != null ? +s.playingAt.toFixed(1) : null,
        overlayHiddenAt: s.overlayHiddenAt != null ? +s.overlayHiddenAt.toFixed(1) : null,
        overlayHidden: s.overlayHidden,
        frameCount: s.frameCount,
        firstFrames: s.firstFrames,
        errors: s.errors,
        sockets: s.sockets,
        video: s.video,
        badLogs: (s.logs || []).filter((l) => /watchdog|stalled|overflow|failed|error|reconnect/i.test(l.text)).slice(-10),
    };
}

function browserUrl(autostart = true) {
    return `http://127.0.0.1:${HTTP_PORT}/?k=${CODE}${autostart ? '&autostart=1' : ''}&gw=1194&gh=834&gdpr=2`;
}

async function launchEdge(label, opts = {}) {
    const page = new EdgePage(label, opts);
    await page.start();
    await page.navigate(opts.url || browserUrl(opts.autostart !== false));
    return page;
}

// ───────────── scenarios ─────────────
async function scenarioStatic() {
    const host = await startHost('static');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    let page = null;
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(1, 3000))) throw new Error('viewer A got no frames');
        await a.waitQuiet(700, 4000);
        const aBefore = a.frames.length;
        page = await launchEdge('static-B', { autostart: true });
        const m = await page.measureActiveJoin(WAIT_MS);
        const aStats = a.stats();
        return {
            mode: 'static',
            description: 'Raw viewer A active on static screen; headless Edge viewer B joins active',
            viewerAFramesBeforeB: aBefore,
            ...m,
            viewerA: aStats,
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (page) await page.stop();
        a.close(); await sleep(80); a.destroy();
        await host.stop();
    }
}

async function scenarioRaw() {
    const host = await startHost('raw');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    const b = new RawClient('B', { wsPort: WS_PORT, code: CODE });
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(15, 3000))) throw new Error('viewer A got no warm burst');
        await a.waitQuiet(700, 4000);
        const aBefore = a.frames.length;
        await b.connect();
        if (!(await b.waitForInitAndFrames(1, 3000))) throw new Error('viewer B got no init/frame');
        const firstKeyAt = b.frames.find((f) => f.key)?.t ?? null;
        await sleep(Number(opt('raw-window-ms', '1500')));
        const bStats = b.stats();
        const within = bStats.frameEvents.filter((f) => f.t <= 1000);
        return {
            mode: 'raw',
            description: 'Raw viewer A active on static screen; raw viewer B joins active; burst frames in 1.5 s',
            waitMs: Number(opt('raw-window-ms', '1500')),
            viewerAFramesBeforeB: aBefore,
            bFramesWithin1s: within.length,
            bKeysWithin1s: within.filter((f) => f.key).length,
            bFirstKeyMs: firstKeyAt,
            bLastFrameMs: bStats.frameEvents.at(-1)?.t ?? null,
            a: a.stats(),
            b: bStats,
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        a.close(); b.close(); await sleep(100); a.destroy(); b.destroy();
        await host.stop();
    }
}

async function scenarioRawForced() {
    const host = await startHost('raw-forced');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    const b = new RawClient('B', { wsPort: WS_PORT, code: CODE });
    let cursor = null;
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(15, 3000))) throw new Error('viewer A got no warm burst');
        await a.waitQuiet(500, 3000);
        // Push the rolling live burst past its cap with real motion; once static
        // again the hub's live burst cache is invalid and B must use the pipeline's
        // forced keyframe + primed P burst path.
        cursor = startCursor(1.5, 'raw-forced-cursor');
        await cursor.wait();
        await cursor.stop(); cursor = null;
        await sleep(200);
        await a.waitQuiet(450, 2500);
        const aBefore = a.frames.length;
        await b.connect();
        if (!(await b.waitForInitAndFrames(1, 3000))) throw new Error('viewer B got no init/frame');
        await sleep(Number(opt('raw-window-ms', '1500')));
        const bStats = b.stats();
        const motionFrames = bStats.frameEvents.filter((f) => f.t <= 1000).length;
        return {
            mode: 'raw-forced',
            description: 'Raw A active; cursor motion invalidates live burst; static; raw B joins -> forced-key burst path',
            viewerAFramesBeforeB: aBefore,
            bFramesWithin1s: motionFrames,
            bFirstKeyMs: bStats.firstKeyMs,
            bLastFrameMs: bStats.frameEvents.at(-1)?.t ?? null,
            a: a.stats(),
            b: bStats,
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (cursor) await cursor.stop();
        a.close(); b.close(); await sleep(100); a.destroy(); b.destroy();
        await host.stop();
    }
}

async function scenarioRawForcedBrowser() {
    const host = await startHost('raw-forced-browser');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    let page = null;
    let cursor = null;
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(15, 3000))) throw new Error('viewer A got no warm burst');
        await a.waitQuiet(500, 3000);
        cursor = startCursor(1.5, 'raw-forced-browser-cursor');
        await cursor.wait();
        await cursor.stop(); cursor = null;
        await sleep(200);
        await a.waitQuiet(450, 2500);
        page = await launchEdge('forced-B', { autostart: true });
        const m = await page.measureActiveJoin(WAIT_MS);
        return {
            mode: 'raw-forced-browser',
            description: 'Raw A active; motion invalidates live burst; static; Edge B joins -> forced-key burst MSE test',
            ...m,
            viewerA: a.stats(),
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (cursor) await cursor.stop();
        if (page) await page.stop();
        a.close(); await sleep(80); a.destroy();
        await host.stop();
    }
}

async function scenarioMotion() {
    const host = await startHost('motion');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    let page = null;
    let cursor = null;
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(1, 3000))) throw new Error('viewer A got no frames');
        await a.waitQuiet(500, 3000);
        cursor = startCursor(6, 'motion-cursor');
        await sleep(1100);
        const aBefore = a.frames.length;
        page = await launchEdge('motion-B', { autostart: true });
        const m = await page.measureActiveJoin(WAIT_MS, { postMs: 350 });
        const aAtEnd = a.stats();
        return {
            mode: 'motion',
            description: 'Raw viewer A active + cursor motion; headless Edge viewer B joins active while motion runs',
            viewerAFramesBeforeB: aBefore,
            ...m,
            viewerA: aAtEnd,
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (cursor) await cursor.stop();
        if (page) await page.stop();
        a.close(); await sleep(80); a.destroy();
        await host.stop();
    }
}

async function scenarioMotionRegression() {
    const host = await startHost('motion-regression');
    let pageA = null, pageB = null, cursor = null;
    try {
        pageA = await launchEdge('motion-A', { autostart: true });
        const firstA = await pageA.waitFor((s) => s.joinAt != null && s.firstAfterJoinAt != null, 6000, 15);
        if (!firstA || firstA.firstAfterJoinAt == null) throw new Error('viewer A did not present');
        await sleep(350);
        const aBefore = await pageA.detail();
        cursor = startCursor(5, 'motion-regression-cursor');
        await sleep(600);
        const aDuringMotionBeforeB = await pageA.detail();
        pageB = await launchEdge('motion-B', { autostart: true });
        const mB = await pageB.measureActiveJoin(WAIT_MS, { postMs: 250 });
        await sleep(800);
        const aAfter = await pageA.detail();
        const bFinal = await pageB.detail();
        const badLogs = (s) => (s?.logs || []).filter((l) => /watchdog|stalled|overflow|failed|error|reconnect/i.test(l.text));
        return {
            mode: 'motion-regression',
            description: 'Edge viewer A already playing; cursor motion; Edge viewer B joins; verify A keeps advancing without errors',
            viewerAFirstPresentedMs: +(firstA.firstAfterJoinAt - firstA.joinAt).toFixed(1),
            viewerAFramesBeforeB: aDuringMotionBeforeB?.frameCount ?? null,
            viewerAFramesAfterB: aAfter?.frameCount ?? null,
            viewerAFramesDeltaAfterB: (aAfter?.frameCount ?? 0) - (aDuringMotionBeforeB?.frameCount ?? 0),
            viewerAMediaTimeAdvanceAfterB: +((aAfter?.lastMediaTime ?? 0) - (aDuringMotionBeforeB?.lastMediaTime ?? 0)).toFixed(4),
            viewerAErrors: aAfter?.errors || [],
            viewerABadLogs: badLogs(aAfter),
            viewerAVideo: aAfter?.video || null,
            viewerBJoinToFirstPresentedMs: mB.joinToFirstPresentedMs,
            viewerBTimedOut: mB.timedOut,
            viewerBErrors: bFinal?.errors || [],
            viewerBBadLogs: badLogs(bFinal),
            viewerBVideo: bFinal?.video || null,
            viewerAInitial: { frameCount: aBefore?.frameCount ?? null },
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (cursor) await cursor.stop();
        if (pageB) await pageB.stop();
        if (pageA) await pageA.stop();
        await host.stop();
    }
}

async function scenarioDropped() {
    const host = await startHost('dropped');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    let page = null;
    let cursor = null;
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(1, 3000))) throw new Error('viewer A got no frames');
        // Stop all client traffic (including protocol pongs) without closing. The
        // server keeps this connection active until the >8 s heartbeat timeout.
        await sleep(80);
        a.mutePongs = true;
        const silentAt = performance.now();
        // Pre-launch headless Edge on about:blank so its startup does not delay the
        // reconnect past the old connection's 8 s heartbeat drop.
        page = new EdgePage('dropped-B', {});
        await page.start();
        const targetJoinRel = Number(opt('dropped-join-ms', '6450'));
        const navLeadMs = Number(opt('dropped-nav-lead-ms', '120'));
        const waitMsBeforeNav = Math.max(0, targetJoinRel - navLeadMs - a.rel(performance.now()));
        await sleep(waitMsBeforeNav);
        await page.navigate(browserUrl(true));
        const joinedState = await page.waitFor((s) => s.joinAt != null, 5000, 5);
        const joinedAtNodeMs = performance.now();
        if (!joinedState || joinedState.joinAt == null) throw new Error('Edge B never sent active join');
        const aStillOpenAtBJoin = !a.closed;
        const reconnectAtRel = a.rel(joinedAtNodeMs);
        const reconnectAfterSilence = +(joinedAtNodeMs - silentAt).toFixed(1);
        // measureActiveJoin sees joinAt already set and times first presented frame.
        const m = await page.measureActiveJoin(WAIT_MS);
        m.joinedAtNodeMs = +joinedAtNodeMs.toFixed(1);
        // Wait for the server heartbeat to drop the silent old connection.
        const closeDeadline = performance.now() + 6000;
        while (!a.closed && performance.now() < closeDeadline) await sleep(50);
        const aClosedRel = a.closedAt != null ? a.rel(a.closedAt) : null;
        await sleep(350);
        const beforePulse = await page.detail();
        cursor = startCursor(1.2, 'dropped-pulse');
        await cursor.wait();
        await cursor.stop(); cursor = null;
        await sleep(250);
        const afterPulse = await page.detail();
        const socketsAfterPulse = afterPulse?.sockets || [];
        return {
            mode: 'dropped',
            description: 'Raw A stops all traffic without closing; Edge B joins after ~6.4 s while A still active; wait for old A heartbeat drop; pulse motion',
            silentAtMs: +a.rel(silentAt).toFixed(1),
            aStillOpenAtBJoin,
            reconnectAtMsAfterAJoin: +reconnectAtRel.toFixed(1),
            reconnectAtMsAfterSilence: reconnectAfterSilence,
            oldAClosedAtMsAfterAJoin: aClosedRel != null ? +aClosedRel.toFixed(1) : null,
            oldAWasDroppedByServer: a.closed,
            ...m,
            postRemovalBeforePulse: compactFinal(beforePulse),
            postRemovalAfterPulse: compactFinal(afterPulse),
            postRemovalFrameDelta: (afterPulse?.frameCount ?? 0) - (beforePulse?.frameCount ?? 0),
            postRemovalMediaTimeAdvance: +((afterPulse?.lastMediaTime ?? 0) - (beforePulse?.lastMediaTime ?? 0)).toFixed(4),
            postRemovalSockets: socketsAfterPulse,
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (cursor) await cursor.stop();
        if (page) await page.stop();
        a.close(); await sleep(80); a.destroy();
        await host.stop();
    }
}

async function scenarioMany() {
    const host = await startHost('many');
    const clients = [];
    let page = null;
    let cursor = null;
    try {
        const n = MANY_VIEWERS;
        for (let i = 0; i < n; i++) {
            const c = new RawClient(`raw-${i + 1}`, { wsPort: WS_PORT, code: CODE });
            clients.push(c);
            await c.connect();
            if (!(await c.waitForInitAndFrames(1, 3000))) throw new Error(`raw client ${i + 1} got no frames`);
        }
        // Wait for the join burst/key deliveries and let the static screen settle.
        await sleep(1000);
        const rawCheck = clients.map((c) => {
            const s = c.stats();
            const firstFrame = s.frameEvents[0];
            return {
                label: c.label,
                ok: s.initCount >= 1 && s.frames >= 15 && s.keys >= 1 && firstFrame?.key === true && s.errors.length === 0,
                frames: s.frames,
                keys: s.keys,
                initCount: s.initCount,
                bytes: s.bytes,
                firstFrameKey: firstFrame?.key ?? null,
                errors: s.errors,
            };
        });
        const samplePromise = sampleHost(host.pid, 2200, 250);
        await sleep(120);
        page = await launchEdge('many-B', { autostart: true });
        const m = await page.measureActiveJoin(WAIT_MS);
        const hostSample = await samplePromise;
        const bFinal = await page.detail();
        const allRawOk = rawCheck.every((r) => r.ok);
        // Optional short motion pulse to check every raw client still receives frames.
        cursor = startCursor(0.9, 'many-pulse');
        await cursor.wait();
        await cursor.stop(); cursor = null;
        await sleep(200);
        const afterPulseFrames = clients.map((c) => c.frames.length);
        return {
            mode: 'many',
            description: `${n} active raw viewers + headless Edge joining active on a static screen`,
            rawClientCount: n,
            rawAllOk: allRawOk,
            rawClients: rawCheck,
            rawFrameCountsBeforeEdge: clients.map((c) => c.frames.length),
            rawFrameCountsAfterPulse: afterPulseFrames,
            ...m,
            viewerBErrors: bFinal?.errors || [],
            viewerBVideo: bFinal?.video || null,
            hostSample,
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (cursor) await cursor.stop();
        if (page) await page.stop();
        for (const c of clients) { c.close(); }
        await sleep(120);
        for (const c of clients) c.destroy();
        await host.stop();
    }
}

async function scenarioThrottle() {
    const host = await startHost('throttle');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    let page = null;
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(1, 3000))) throw new Error('viewer A got no frames');
        await a.waitQuiet(700, 4000);
        const bytesPerSec = Math.round(THROTTLE_MBPS * 1_000_000 / 8);
        page = await launchEdge('throttle-B', {
            autostart: true,
            throttle: {
                latencyMs: THROTTLE_LATENCY_MS,
                downloadBytesPerSec: bytesPerSec,
                uploadBytesPerSec: bytesPerSec,
            },
        });
        const m = await page.measureActiveJoin(THROTTLE_WAIT_MS, { postMs: 350 });
        return {
            mode: 'throttle',
            description: `Static raw A active; Edge B joining over CDP Network.emulateNetworkConditions ${THROTTLE_MBPS} Mbps / ${THROTTLE_LATENCY_MS} ms RTT`,
            throttle: {
                mbps: THROTTLE_MBPS,
                latencyMs: THROTTLE_LATENCY_MS,
                downloadBytesPerSec: bytesPerSec,
                uploadBytesPerSec: bytesPerSec,
            },
            waitMs: THROTTLE_WAIT_MS,
            ...m,
            viewerA: a.stats(),
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (page) await page.stop();
        a.close(); await sleep(80); a.destroy();
        await host.stop();
    }
}

async function scenarioOldDevice() {
    const host = await startHost('old-device');
    const a = new RawClient('A', { wsPort: WS_PORT, code: CODE });
    let page = null;
    try {
        await a.connect();
        if (!(await a.waitForInitAndFrames(1, 3000))) throw new Error('viewer A got no frames');
        await a.waitQuiet(700, 4000);
        page = await launchEdge('old-device-B', {
            autostart: true,
            cpuThrottle: CPU_THROTTLE,
        });
        const m = await page.measureActiveJoin(THROTTLE_WAIT_MS, { postMs: 350 });
        return {
            mode: 'old-device',
            description: `Static raw A active; Edge B joining with CDP Emulation.setCPUThrottlingRate ${CPU_THROTTLE}x`,
            cpuThrottlingRate: CPU_THROTTLE,
            waitMs: THROTTLE_WAIT_MS,
            ...m,
            viewerA: a.stats(),
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        if (page) await page.stop();
        a.close(); await sleep(80); a.destroy();
        await host.stop();
    }
}

async function scenarioFirstViewer() {
    const host = await startHost('first-viewer');
    const a = new RawClient('A-first', { wsPort: WS_PORT, code: CODE });
    let page = null;
    try {
        await a.connect();
        const got = await a.waitForInitAndFrames(15, 3000);
        const rawFirst = {
            gotWarmBurst: got,
            initMs: a.inits[0]?.t ?? null,
            firstKeyMs: a.frames[0]?.t ?? null,
            all15FramesMs: got ? a.frames[14]?.t ?? null : null,
            stats: a.stats(),
        };
        a.close(); await sleep(80); a.destroy();
        // Wait for the host to leave live mode and rebuild the idle warm anchor.
        const logBefore = readLog(host.logPath);
        const startIdx = logBefore.lastIndexOf('live mode off');
        await waitLogLine(host.logPath, (t) => {
            const i = t.indexOf('live mode off', Math.max(0, startIdx));
            return i >= 0 && t.indexOf('warm anchor cached', i) >= 0;
        }, 5000);
        await sleep(350);

        page = await launchEdge('first-tap', { autostart: false });
        // Wait until the passive page has received the cached anchor and is ready.
        let pre = await page.waitFor((s) => s.passiveJoinAt != null && s.video &&
            s.video.vw > 0 && s.video.buffered.length > 0 &&
            s.video.buffered[s.video.buffered.length - 1][1] >= 0.15, 7000, 20);
        await sleep(400);
        const preState = await page.detail();
        const clickRes = await page.cdp.send('Runtime.evaluate', {
            expression: `(() => {
                const lj = window.__lj;
                lj.clickAt = performance.now();
                document.getElementById('ov-btn').click();
                return lj.clickAt;
            })()`,
            returnByValue: true,
        });
        const clickAt = clickRes.result?.value;
        let afterClick = null;
        const deadline = performance.now() + 4000;
        while (performance.now() < deadline) {
            const s = await page.state();
            if (s && s.firstAfterClickAt != null) { afterClick = s; break; }
            await sleep(8);
        }
        await sleep(250);
        const final = await page.detail();
        return {
            mode: 'first-viewer',
            description: 'Sole raw first-viewer warm burst + sole Edge passive prewarm then real button tap',
            rawFirstViewer: rawFirst,
            passiveJoinToPreloaded: pre && pre.passiveJoinAt != null ? pre : null,
            preClick: compactFinal(preState),
            clickAt: clickAt != null ? +clickAt.toFixed(1) : null,
            clickToFirstPresentedMs: afterClick && clickAt != null
                ? +(afterClick.firstAfterClickAt - clickAt).toFixed(1) : null,
            clickToPlayingMs: final?.playingAt != null && clickAt != null
                ? +(final.playingAt - clickAt).toFixed(1) : null,
            clickToOverlayHiddenMs: final?.overlayHiddenAt != null && clickAt != null
                ? +(final.overlayHiddenAt - clickAt).toFixed(1) : null,
            timedOut: !afterClick,
            final: compactFinal(final),
            consoleErrors: page.consoleErrors.slice(),
            hostLog: hostLogSummary(host.logPath),
        };
    } finally {
        try { a.close(); a.destroy(); } catch {}
        if (page) await page.stop();
        await host.stop();
    }
}

const SCENARIOS = {
    static: scenarioStatic,
    raw: scenarioRaw,
    'raw-forced': scenarioRawForced,
    'raw-forced-browser': scenarioRawForcedBrowser,
    motion: scenarioMotion,
    'motion-regression': scenarioMotionRegression,
    dropped: scenarioDropped,
    many: scenarioMany,
    throttle: scenarioThrottle,
    'old-device': scenarioOldDevice,
    'first-viewer': scenarioFirstViewer,
};

async function main() {
    fs.mkdirSync(PROFILE_ROOT, { recursive: true });
    fs.mkdirSync(path.dirname(jsonOut), { recursive: true });
    const startedAt = new Date().toISOString();
    const results = {};
    for (const mode of modes) {
        process.stderr.write(`[live-join-bench] ${mode} ...\n`);
        const t0 = performance.now();
        try {
            const r = await SCENARIOS[mode]();
            r.elapsedMs = +(performance.now() - t0).toFixed(0);
            results[mode] = r;
            const summary = r.joinToFirstPresentedMs != null
                ? `join->presented ${r.joinToFirstPresentedMs} ms` + (r.timedOut ? ' (TIMEOUT)' : '')
                : (r.viewerBJoinToFirstPresentedMs != null
                    ? `B join->presented ${r.viewerBJoinToFirstPresentedMs} ms`
                    : (r.clickToFirstPresentedMs != null ? `tap->presented ${r.clickToFirstPresentedMs} ms` : 'done'));
            process.stderr.write(`[live-join-bench] ${mode}: ${summary} (${results[mode].elapsedMs} ms)\n`);
        } catch (e) {
            results[mode] = { mode, error: String(e && e.stack || e) };
            process.stderr.write(`[live-join-bench] ${mode}: ERROR ${e}\n`);
        }
        // Let the virtual display teardown settle before the next host binds ports/display.
        await sleep(250);
    }
    const output = {
        benchmark: '10wh-live-join-anchor',
        binary,
        modes,
        options: {
            httpPort: HTTP_PORT, wsPort: WS_PORT, waitMs: WAIT_MS,
            throttleWaitMs: THROTTLE_WAIT_MS, settleMs: SETTLE_MS,
            throttleMbps: THROTTLE_MBPS, throttleLatencyMs: THROTTLE_LATENCY_MS,
            cpuThrottle: CPU_THROTTLE, manyViewers: MANY_VIEWERS,
        },
        startedAt,
        finishedAt: new Date().toISOString(),
        results,
    };
    console.log(JSON.stringify(output, null, 2));
    fs.writeFileSync(jsonOut, JSON.stringify(output, null, 2));
    try { fs.rmSync(PROFILE_ROOT, { recursive: true, force: true }); } catch {}
    const failed = Object.values(results).some((r) => r && r.error);
    process.exit(failed ? 1 : 0);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
    main().catch((e) => {
        console.error(e);
        runCleanupSync();
        process.exit(1);
    });
}
