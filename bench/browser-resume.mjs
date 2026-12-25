// Verifies sparse idle → active resume in a real browser engine (headless Edge):
// plays the page with autostart=1, lets it go idle, starts cursor movement on the
// virtual display, and measures how quickly new video frames resume.
import { spawn, execFileSync } from 'node:child_process';
import fs from 'node:fs';

const url = process.argv[2] || 'http://127.0.0.1:8787/?k=123456&autostart=1&gw=1194&gh=834&gdpr=2';
const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const ROOT = new URL('..', import.meta.url).pathname;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const port = 19450;
const profile = '/tmp/edge-resume-bench';
fs.rmSync(profile, { recursive: true, force: true });

const edge = spawn(EDGE, [
    '--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
    '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling', url,
], { stdio: ['ignore', 'ignore', 'ignore'] });

async function target() {
    const start = performance.now();
    while (performance.now() - start < 8000) {
        try {
            const list = await (await fetch(`http://127.0.0.1:${port}/json`)).json();
            const urlPort = new URL(url).port;
            const page = list.find((t) => t.type === 'page' && t.url.includes(`:${urlPort}/`) && t.url.includes('?'));
            if (page) return page;
        } catch {}
        await sleep(40);
    }
    throw new Error('no CDP target');
}
const t = await target();
const ws = new WebSocket(t.webSocketDebuggerUrl);
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
let id = 0; const pending = new Map();
ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) {
        const p = pending.get(m.id); pending.delete(m.id);
        m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
    } else if (m.method === 'Runtime.exceptionThrown') {
        console.log('[page exception]', m.params.exceptionDetails.text);
    } else if (m.method === 'Runtime.consoleAPICalled') {
        const text = m.params.args.map((a) => a.value ?? a.description).join(' ');
        if (m.params.type === 'error') console.log('[page error]', text);
    }
};
const send = (method, params = {}) => new Promise((res, rej) => { const n = ++id; pending.set(n, { res, rej }); ws.send(JSON.stringify({ id: n, method, params })); });
await send('Runtime.enable');
const evalJs = async (expr) => {
    const r = await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true });
    return r.result?.value;
};
const state = async () => JSON.parse(await evalJs(`JSON.stringify((() => {
  const v = document.getElementById('screen');
  let end = 0, start = 0, ranges = 0;
  if (v.buffered.length) { ranges = v.buffered.length; start = v.buffered.start(ranges - 1); end = v.buffered.end(ranges - 1); }
  return { ct: v.currentTime, end, ranges, rs: v.readyState, paused: v.paused,
           hidden: document.getElementById('overlay').classList.contains('hidden'),
           stats: document.getElementById('stats').textContent };
})())`));

// Wait until stream is actually running.
let s;
for (let i = 0; i < 100; i++) {
    s = await state();
    if (s.rs >= 2 && s.hidden) break;
    await sleep(50);
}
console.log('connected:', s);
await sleep(2500);
const idleA = await state();
await sleep(1500);
const idleB = await state();
console.log('idle before:', idleA, '→ idle after 1.5s:', idleB, 'buffered growth', +(idleB.end - idleA.end).toFixed(4));

const cursor = spawn('swift', [`${ROOT}bench/cursor-activity.swift`, '5'], { stdio: ['ignore', 'pipe', 'pipe'] });
const startAt = performance.now();
let resumedAt = null, resumeState = null, last = idleB;
const timeline = [];
for (let i = 0; i < 70; i++) {
    await sleep(60);
    const cur = await state();
    if (!resumedAt && cur.end > idleB.end + 0.08) {
        resumedAt = performance.now() - startAt;
        resumeState = cur;
    }
    if (i % 6 === 0) timeline.push({ ms: Math.round(performance.now() - startAt), ct: +cur.ct.toFixed(3), end: +cur.end.toFixed(3), stats: cur.stats });
    last = cur;
    if (resumedAt && performance.now() - startAt > resumedAt + 1200) break;
}
console.log('resume: first new buffered media after', resumedAt === null ? 'TIMEOUT' : resumedAt.toFixed(0) + ' ms', resumeState || '');
console.log('timeline:', JSON.stringify(timeline));
try { cursor.kill('SIGTERM'); } catch {}
ws.close();
edge.kill('SIGTERM');
await sleep(200);
process.exit(resumedAt === null ? 1 : 0);
