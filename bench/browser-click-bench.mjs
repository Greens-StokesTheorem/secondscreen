// Headless Edge (CDP) benchmark: time from tapping "Tap to connect" to first
// presented video frame, plus page navigation timings.
// Usage: node bench/browser-click-bench.mjs [url] [iterations] [--json out.json]
// The page is loaded WITHOUT autostart so the benchmark clicks the real button.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
const url = process.argv[2] || 'http://127.0.0.1:8787/?k=123456&gw=1194&gh=834&gdpr=2';
const iterations = Number(process.argv[3] || 3);
const jsonIdx = process.argv.indexOf('--json');
const jsonOut = jsonIdx >= 0 ? process.argv[jsonIdx + 1] : null;
const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitTarget(port, timeoutMs = 8000) {
    const start = performance.now();
    while (performance.now() - start < timeoutMs) {
        try {
            const r = await fetch(`http://127.0.0.1:${port}/json`);
            const list = await r.json();
            const urlPort = new URL(url).port;
            const page = list.find((t) => t.type === 'page' && t.url.includes(`:${urlPort}/`) && t.url.includes('?'));
            if (page) return page;
        } catch {}
        await sleep(40);
    }
    throw new Error('no CDP page target');
}

function cdpClient(wsUrl) {
    return new Promise((resolve, reject) => {
        const ws = new WebSocket(wsUrl);
        let nextId = 0; const pending = new Map();
        ws.onmessage = (ev) => {
            const msg = JSON.parse(ev.data);
            if (msg.id && pending.has(msg.id)) {
                const { resolve: rs, reject: rj } = pending.get(msg.id); pending.delete(msg.id);
                msg.error ? rj(new Error(JSON.stringify(msg.error))) : rs(msg.result);
            }
        };
        ws.onopen = () => resolve({
            send: (method, params = {}) => new Promise((rs, rj) => { const id = ++nextId; pending.set(id, { resolve: rs, reject: rj }); ws.send(JSON.stringify({ id, method, params })); }),
            close: () => ws.close(),
        });
        ws.onerror = reject;
    });
}

async function evaluate(cdp, expression, awaitPromise = false) {
    const res = await cdp.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise });
    return res.result?.value;
}

async function oneRun(idx) {
    const port = 19400 + idx;
    const profile = `/tmp/edge-click-bench-${idx}`;
    fs.rmSync(profile, { recursive: true, force: true });
    const child = spawn(EDGE, [
        '--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
        '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
        '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling',
        url,
    ], { stdio: ['ignore', 'ignore', 'pipe'] });
    let stderr = ''; child.stderr.on('data', (d) => { stderr += d.toString(); });
    let target;
    try { target = await waitTarget(port); } catch (e) { child.kill('SIGKILL'); throw new Error(e.message + ' ' + stderr.slice(-500)); }
    const cdp = await cdpClient(target.webSocketDebuggerUrl);
    await cdp.send('Runtime.enable');
    await cdp.send('Page.enable');
    // Wait for the page's own script and fonts/layout to be ready.
    const deadline = performance.now() + 5000;
    while (performance.now() < deadline) {
        const ready = await evaluate(cdp, `document.readyState === 'complete' && !!document.getElementById('ov-btn') && !!document.getElementById('screen')`);
        if (ready) break;
        await sleep(25);
    }
    await sleep(80);
    const nav = JSON.parse(await evaluate(cdp, `JSON.stringify((() => {
      const n = performance.getEntriesByType('navigation')[0] || {};
      return { domContentLoaded: n.domContentLoadedEventEnd, loadEvent: n.loadEventEnd, duration: n.duration, responseEnd: n.responseEnd, requestStart: n.requestStart };
    })())`));
    const armed = await evaluate(cdp, `(() => {
      const b = window.__bench = { armedAt: performance.now() };
      const v = document.getElementById('screen');
      const btn = document.getElementById('ov-btn');
      const overlay = document.getElementById('overlay');
      btn.addEventListener('click', () => { b.clickAt = performance.now(); }, true);
      v.addEventListener('playing', () => { if (!b.playingAt) b.playingAt = performance.now(); }, true);
      new MutationObserver(() => {
        if (overlay.classList.contains('hidden') && !b.overlayHiddenAt) b.overlayHiddenAt = performance.now();
      }).observe(overlay, { attributes: true, attributeFilter: ['class'] });
      const onFrame = (now, meta) => {
        // Fires for the preloaded cached frame (possibly before the tap) as well.
        if (!b.preFirstPresentedAt) { b.preFirstPresentedAt = performance.now(); b.frameMediaTime = meta.mediaTime; }
      };
      if (typeof v.requestVideoFrameCallback === 'function') {
        v.requestVideoFrameCallback(onFrame);
      }
      return 'armed';
    })()`);
    if (armed !== 'armed') throw new Error('could not arm page');
    await sleep(60);
    await evaluate(cdp, `(() => {
      const v = document.getElementById('screen');
      const b = window.__bench;
      b.preClick = { ct: v.currentTime, rs: v.readyState, vw: v.videoWidth, vh: v.videoHeight,
                     buffered: v.buffered.length ? v.buffered.end(v.buffered.length - 1) : 0,
                     prePresented: !!b.preFirstPresentedAt,
                     prePresentedBeforeClick: !!b.preFirstPresentedAt && b.preFirstPresentedAt < performance.now() };
      document.getElementById('ov-btn').click();
      // Register a fresh callback right after the click so we can time the first
      // frame presented at/after the tap even when a preloaded frame was already
      // on screen behind the overlay.
      if (typeof v.requestVideoFrameCallback === 'function') {
        v.requestVideoFrameCallback((now, meta) => {
          if (!b.postClickPresentedAt) { b.postClickPresentedAt = performance.now(); b.postClickMediaTime = meta.mediaTime; }
        });
      }
      return 'clicked';
    })()`);
    // Poll inside the page until the first post-click frame has been presented.
    const t0 = performance.now();
    let snapshot = null;
    while (performance.now() - t0 < 4000) {
        snapshot = JSON.parse(await evaluate(cdp, `JSON.stringify((() => {
          const b = window.__bench || {}; const v = document.getElementById('screen');
          return { b, ct: v.currentTime, rs: v.readyState, paused: v.paused, vw: v.videoWidth, vh: v.videoHeight,
                   hidden: document.getElementById('overlay').classList.contains('hidden'),
                   stats: document.getElementById('stats').textContent };
        })())`));
        if (snapshot.b.postClickPresentedAt) break;
        await sleep(8);
    }
    // Let it play a bit and collect final state (frame/bitrate).
    await sleep(1200);
    const final = JSON.parse(await evaluate(cdp, `JSON.stringify((() => {
      const v = document.getElementById('screen');
      const ranges = []; for (let i = 0; i < v.buffered.length; i++) ranges.push([v.buffered.start(i), v.buffered.end(i)]);
      return { ct: v.currentTime, rs: v.readyState, paused: v.paused, ranges, error: v.error ? v.error.code : null,
               stats: document.getElementById('stats').textContent };
    })())`));
    const b = snapshot?.b || {};
    const out = {
        clickToOverlayHiddenMs: b.overlayHiddenAt && b.clickAt ? +(b.overlayHiddenAt - b.clickAt).toFixed(1) : null,
        clickToPlayingEventMs: b.playingAt && b.clickAt ? +(b.playingAt - b.clickAt).toFixed(1) : null,
        clickToFirstPresentedMs: b.postClickPresentedAt && b.clickAt ? +(b.postClickPresentedAt - b.clickAt).toFixed(1) : null,
        preloadedBeforeClick: !!(b.preFirstPresentedAt && b.clickAt && b.preFirstPresentedAt < b.clickAt),
        preClick: b.preClick || null,
        nav: { domContentLoaded: +nav.domContentLoaded?.toFixed?.(1), loadEvent: +nav.loadEvent?.toFixed?.(1), requestStart: +nav.requestStart?.toFixed?.(1), responseEnd: +nav.responseEnd?.toFixed?.(1) },
        firstSnapshot: snapshot ? { ct: snapshot.ct, rs: snapshot.rs, hidden: snapshot.hidden, paused: snapshot.paused, vw: snapshot.vw, vh: snapshot.vh, stats: snapshot.stats } : null,
        final,
    };
    cdp.close();
    child.kill('SIGTERM');
    await sleep(120);
    if (child.exitCode === null) child.kill('SIGKILL');
    return out;
}

const runs = [];
for (let i = 0; i < iterations; i++) {
    try { runs.push(await oneRun(i)); } catch (e) { runs.push({ error: String(e) }); }
    await sleep(350);
}
function st(key) {
    const v = runs.map((r) => r[key]).filter((x) => typeof x === 'number').sort((a, b) => a - b);
    if (!v.length) return null;
    return { mean: +(v.reduce((a, b) => a + b, 0) / v.length).toFixed(1), median: +(v[Math.floor(v.length / 2)]).toFixed(1), min: +v[0].toFixed(1), max: +v[v.length - 1].toFixed(1) };
}
const summary = {
    url, iterations,
    clickToOverlayHiddenMs: st('clickToOverlayHiddenMs'),
    clickToPlayingEventMs: st('clickToPlayingEventMs'),
    clickToFirstPresentedMs: st('clickToFirstPresentedMs'),
    preloadedBeforeClickRuns: runs.filter((r) => r.preloadedBeforeClick).length,
    navLoadEventMs: { mean: +(runs.map((r) => r.nav?.loadEvent).reduce((a, b) => a + b, 0) / runs.length).toFixed(1) },
    runs,
};
console.log(JSON.stringify(summary, null, 2));
if (jsonOut) fs.writeFileSync(jsonOut, JSON.stringify(summary, null, 2));
