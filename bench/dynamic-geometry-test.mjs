// End-to-end auto-fit / dynamic geometry test against a test host
// (default http://127.0.0.1:18787, access code 123456, run with --no-arrange).
// Uses CDP device-metrics emulation so the page's real screen.width/height +
// devicePixelRatio change, which exercises the same resize/orientation path a
// rotating tablet takes. Verifies host health geometry, process PID (exec keeps
// PID), reconnected video dimensions, aspect ratio preservation, and no page errors.
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';

const base = (process.argv[2] || 'http://127.0.0.1:18787').replace(/\/$/, '');
const code = process.argv[3] || '123456';
const jsonOut = process.argv[4] || new URL('./results/v2-dynamic-geometry.json', import.meta.url).pathname;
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

const profile = '/tmp/edge-geometry-test';
fs.rmSync(profile, { recursive: true, force: true });
const cdpPort = 19480;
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
        pageErrors.push(m.params.exceptionDetails.text + ' ' + (m.params.exceptionDetails.exception?.description || ''));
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

async function emulate(width, height, dpr, orientationType, angle) {
    await send('Emulation.setDeviceMetricsOverride', {
        width, height, deviceScaleFactor: dpr, mobile: true,
        screenWidth: width, screenHeight: height,
        screenOrientation: { type: orientationType, angle },
    });
}
async function pageState() {
    const text = await evalJs(`JSON.stringify((() => {
      const v = document.getElementById('screen');
      const b = []; for (let i = 0; i < v.buffered.length; i++) b.push([+v.buffered.start(i).toFixed(3), +v.buffered.end(i).toFixed(3)]);
      return { screenW: screen.width, screenH: screen.height, dpr: window.devicePixelRatio,
               innerW: window.innerWidth, innerH: window.innerHeight,
               vw: v.videoWidth, vh: v.videoHeight, readyState: v.readyState, paused: v.paused,
               ct: +v.currentTime.toFixed(3), buffered: b,
               overlayHidden: document.getElementById('overlay').classList.contains('hidden'),
               stats: document.getElementById('stats').textContent, title: document.title };
    })())`);
    return text ? JSON.parse(text) : null;
}
async function waitFor(desc, fn, timeoutMs = 10000) {
    const start = now();
    let last = null;
    while (now() - start < timeoutMs) {
        try { last = await fn(); } catch (e) { last = { error: String(e) }; }
        if (last && last.ok) return { ms: +(now() - start).toFixed(0), value: last };
        await sleep(80);
    }
    throw new Error(`timeout waiting for ${desc}; last=${JSON.stringify(last)}`);
}
// Headless Edge drops readyState back to 1 once a sparse stream's primed burst is
// consumed, even though videoWidth/Height are valid and frames have played. Accept
// any of readyState>=2, advanced currentTime, or buffered media as "live".
function hasVideo(s) {
    return !!(s && s.vw > 0 && s.overlayHidden &&
        (s.readyState >= 2 || s.ct > 0.01 || (Array.isArray(s.buffered) && s.buffered.length > 0)));
}

const results = { base, steps: [] };
const initialPid = pidOnPort();
results.pidBefore = initialPid;
results.initialHealth = await health();

// 1) Emulated iPad Pro 11 landscape: should match the default geometry (no restart).
await sleep(300);
await emulate(1194, 834, 2, 'landscapePrimary', 90);
{
    const t0 = now();
    await send('Page.navigate', { url: `${base}/?k=${code}&autostart=1` });
    const w = await waitFor('initial page playing 2388x1668', async () => {
        const s = await pageState();
        return hasVideo(s) && s.vw === 2388 && s.vh === 1668 ? { ok: true, state: s } : { ok: false, state: s };
    }, 8000);
    results.steps.push({ phase: 'initial-landscape', elapsedMs: +(now() - t0).toFixed(0),
        health: await health(), pid: pidOnPort(), wantW: 2388, wantH: 1668, state: w.value.state });
}

// Reconfigure via emulation and wait for (a) the host /healthz geometry to change,
// (b) the page to reconnect with the new video dimensions. The host re-execs itself,
// so the PID on the listening port must stay identical.
async function reconfigStep({ phase, width, height, dpr, orientation, angle, wantHealth, wantW, wantH, aspect }) {
    const before = { health: await health(), pid: pidOnPort() };
    const t0 = now();
    await emulate(width, height, dpr, orientation, angle);
    const h = await waitFor(`health ${wantHealth}`, async () => {
        const g = await health(); return { ok: g === wantHealth, health: g };
    }, 10000);
    const healthChangeMs = +(now() - t0).toFixed(0);
    const p = await waitFor(`page ready ${wantW}x${wantH}`, async () => {
        const s = await pageState();
        return s && s.vw === wantW && s.vh === wantH && hasVideo(s) ? { ok: true, state: s } : { ok: false, state: s };
    }, 10000);
    const step = { phase, fromHealth: before.health, health: h.value.health, pid: pidOnPort(),
        wantW, wantH, healthChangeMs, totalMs: +(now() - t0).toFixed(0), state: p.value.state };
    if (aspect) {
        const wantedAspect = aspect.w / aspect.h, actualAspect = wantW / wantH;
        step.wantedAspect = +wantedAspect.toFixed(4);
        step.videoAspect = +actualAspect.toFixed(4);
        step.aspectErrorPct = +(Math.abs(actualAspect / wantedAspect - 1) * 100).toFixed(3);
    }
    results.steps.push(step);
}

// 2) Rotate to portrait: 834x1194 @2 -> exact 1668x2388 backing.
await reconfigStep({ phase: 'rotate-portrait', width: 834, height: 1194, dpr: 2,
    orientation: 'portraitPrimary', angle: 0, wantHealth: 'ok 834x1194@2',
    wantW: 1668, wantH: 2388, aspect: { w: 834, h: 1194 } });

// 3) Arbitrary Retina tablet panel 1389x842 @2 -> sanitized 1308x792@2
//    (aspect preserved within the H.264 level-5.1 macroblock budget at 60 fps).
await reconfigStep({ phase: 'fit-1389x842-at-2x', width: 1389, height: 842, dpr: 2,
    orientation: 'landscapePrimary', angle: 90, wantHealth: 'ok 1308x792@2',
    wantW: 2616, wantH: 1584, aspect: { w: 1389, h: 842 } });

// 4) Small 1x panel 320x240 -> scaled up uniformly to the safe 800x600 floor
//    (WindowServer mis-sizes virtual displays below ~480 pt short side / 800 pt long side).
await reconfigStep({ phase: 'small-320x240-at-1x', width: 320, height: 240, dpr: 1,
    orientation: 'landscapePrimary', angle: 90, wantHealth: 'ok 800x600@1',
    wantW: 800, wantH: 600, aspect: { w: 320, h: 240 } });

// 5) Small Retina panel 320x240 @2 -> 800x600@2 (1600x1200 backing, HiDPI forced).
await reconfigStep({ phase: 'small-320x240-at-2x', width: 320, height: 240, dpr: 2,
    orientation: 'landscapePrimary', angle: 90, wantHealth: 'ok 800x600@2',
    wantW: 1600, wantH: 1200, aspect: { w: 320, h: 240 } });

// 6) Large Retina tablet 1366x1024 @2 (iPad Pro 12.9"/13") at 60 fps -> downscaled
//    to 1176x882@2 (2352x1764 backing) to stay inside level-5.1 60 fps macroblocks.
await reconfigStep({ phase: 'fit-1366x1024-at-2x', width: 1366, height: 1024, dpr: 2,
    orientation: 'landscapePrimary', angle: 90, wantHealth: 'ok 1176x882@2',
    wantW: 2352, wantH: 1764, aspect: { w: 1366, h: 1024 } });

// 7) 1x 1920x1080 panel -> 1920x1080@1 (backing 1920x1080), no HiDPI.
await reconfigStep({ phase: 'fit-1920x1080-at-1x', width: 1920, height: 1080, dpr: 1,
    orientation: 'landscapePrimary', angle: 90, wantHealth: 'ok 1920x1080@1',
    wantW: 1920, wantH: 1080, aspect: { w: 1920, h: 1080 } });

// Quiescence: no restart loop — health, PID and video stay stable after the last change.
await sleep(900);
results.quiescent = { health: await health(), pid: pidOnPort(), state: await pageState() };
results.pidAfter = pidOnPort();
results.pidPreservedAcrossReconfigs = initialPid !== '' && results.pidAfter === initialPid;
results.pageErrors = pageErrors;
const ok = results.pidPreservedAcrossReconfigs && pageErrors.length === 0 &&
    results.initialHealth === 'ok 1194x834@2' &&
    results.quiescent.health === 'ok 1920x1080@1' &&
    results.quiescent.pid === initialPid &&
    results.quiescent.state && results.quiescent.state.vw === 1920 &&
    results.steps.every((s) => s.state && s.health && s.pid === initialPid &&
        s.state.vw === s.wantW && s.state.vh === s.wantH);
results.ok = !!ok;
console.log(JSON.stringify(results, null, 2));
fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));

ws.close();
edge.kill('SIGKILL');
process.exit(ok ? 0 : 1);
