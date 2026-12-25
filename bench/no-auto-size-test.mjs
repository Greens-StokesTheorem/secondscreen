// Verifies --no-auto-size keeps the startup geometry fixed even when a tablet
// reports a very different panel. Start a test host with:
//   SECONDSCREEN_NO_UI=1 SecondScreen --access-code 123456 --http-port 18787 \
//     --ws-port 18788 --no-arrange --no-auto-size --width 1194 --height 834 --scale 2
// then run: node bench/no-auto-size-test.mjs [base] [code] [jsonOut] [logPath]
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';

const base = (process.argv[2] || 'http://127.0.0.1:18787').replace(/\/$/, '');
const code = process.argv[3] || '123456';
const jsonOut = process.argv[4] || new URL('./results/v2-dynamic-no-auto.json', import.meta.url).pathname;
const logPath = process.argv[5] || '';
const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const now = () => performance.now();

async function health() {
    try {
        const r = await fetch(`${base}/healthz`, { cache: 'no-store' });
        const text = (await r.text()).trim();
        return r.ok ? text : null;
    } catch { return null; }
}
function pidOnPort() {
    try {
        return execSync(`lsof -ti tcp:${new URL(base).port} -sTCP:LISTEN | head -1`, { encoding: 'utf8' }).trim();
    } catch { return ''; }
}

const healthBefore = await health();
const pidBefore = pidOnPort();
const profile = '/tmp/edge-no-auto-size';
fs.rmSync(profile, { recursive: true, force: true });
const cdpPort = 19482;
const edge = spawn(EDGE, [
    '--headless=new', `--remote-debugging-port=${cdpPort}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
    '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling',
    'about:blank',
], { stdio: ['ignore', 'ignore', 'ignore'] });

async function target() {
    for (let i = 0; i < 100; i++) {
        try {
            const list = await (await fetch(`http://127.0.0.1:${cdpPort}/json`)).json();
            const page = list.find((t) => t.type === 'page');
            if (page) return page;
        } catch {}
        await sleep(50);
    }
    throw new Error('no CDP target');
}
const t = await target();
const ws = new WebSocket(t.webSocketDebuggerUrl);
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
let id = 0; const pending = new Map(); const pageErrors = [];
ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) {
        const p = pending.get(m.id); pending.delete(m.id);
        m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
    } else if (m.method === 'Runtime.exceptionThrown') {
        pageErrors.push(m.params.exceptionDetails.text);
    } else if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') {
        pageErrors.push(m.params.args.map((a) => a.value ?? a.description).join(' '));
    }
};
const send = (method, params = {}) => new Promise((res, rej) => { const n = ++id; pending.set(n, { res, rej }); ws.send(JSON.stringify({ id: n, method, params })); });
const evalJs = async (expression) => {
    const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
    return r.result?.value;
};
await send('Runtime.enable');
await send('Page.enable');
async function pageState() {
    const text = await evalJs(`JSON.stringify((() => {
      const v = document.getElementById('screen');
      const b = []; for (let i = 0; i < v.buffered.length; i++) b.push([+v.buffered.start(i).toFixed(3), +v.buffered.end(i).toFixed(3)]);
      return { screenW: screen.width, screenH: screen.height, dpr: window.devicePixelRatio,
               vw: v.videoWidth, vh: v.videoHeight, readyState: v.readyState, paused: v.paused,
               ct: +v.currentTime.toFixed(3), buffered: b,
               overlayHidden: document.getElementById('overlay').classList.contains('hidden'),
               stats: document.getElementById('stats').textContent, title: document.title };
    })())`);
    return text ? JSON.parse(text) : null;
}
function hasVideo(s) {
    return !!(s && s.vw > 0 && s.overlayHidden &&
        (s.readyState >= 2 || s.ct > 0.01 || (Array.isArray(s.buffered) && s.buffered.length > 0)));
}

// A 1389x842 @2 panel that would be refit to 1308x792@2 if auto-size were enabled.
await send('Emulation.setDeviceMetricsOverride', {
    width: 1389, height: 842, deviceScaleFactor: 2, mobile: true,
    screenWidth: 1389, screenHeight: 842,
    screenOrientation: { type: 'landscapePrimary', angle: 90 },
});
const t0 = now();
await send('Page.navigate', { url: `${base}/?k=${code}&autostart=1` });
let state = null;
while (now() - t0 < 8000) {
    state = await pageState();
    if (hasVideo(state)) break;
    await sleep(80);
}
const readyMs = +(now() - t0).toFixed(0);
// Give any (incorrect) reconfigure time to happen, then confirm nothing changed.
await sleep(1500);
let stateAfter = null;
for (let i = 0; i < 50; i++) {
    stateAfter = await pageState();
    if (hasVideo(stateAfter)) break;
    await sleep(80);
}
const healthAfter = await health();
const pidAfter = pidOnPort();
let autoFitLogLines = null;
if (logPath && fs.existsSync(logPath)) {
    autoFitLogLines = (fs.readFileSync(logPath, 'utf8').match(/auto-fit|reconfiguring virtual display/g) || []).length;
}
const ok = healthBefore === 'ok 1194x834@2' && healthAfter === 'ok 1194x834@2' &&
    pidBefore !== '' && pidAfter === pidBefore &&
    hasVideo(state) && stateAfter && stateAfter.vw === 2388 && stateAfter.vh === 1668 &&
    stateAfter.screenW === 1389 && stateAfter.screenH === 842 && stateAfter.dpr === 2 &&
    (autoFitLogLines === null || autoFitLogLines === 0) && pageErrors.length === 0;
const results = { base, healthBefore, pidBefore, readyMs, reported: state && {
    screenW: state.screenW, screenH: state.screenH, dpr: state.dpr }, state,
    stateAfter, healthAfter, pidAfter, autoFitLogLines, pageErrors, ok: !!ok };
console.log(JSON.stringify(results, null, 2));
fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
ws.close();
edge.kill('SIGKILL');
process.exit(ok ? 0 : 1);
