// Verifies that the v1 (pre-optimization) browser page still works against the
// new server: serves /tmp/old-page.html on :18789 while the new host runs on
// :8787/:8788 (or pass LEGACY_WS_PORT=18788 to target a test host on 18787/18788;
// the page's hardcoded WS_PORT is rewritten in memory for that case) and drives
// headless Edge. The v1 page sends no geometry field, so auto-fit must ignore it.
import { spawn, execFileSync } from 'node:child_process';
import http from 'node:http';
import fs from 'node:fs';

const PORT = 18789;
const WS_PORT = Number(process.env.LEGACY_WS_PORT || 8788);
const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const ROOT = new URL('..', import.meta.url).pathname;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const page = Buffer.from(fs.readFileSync('/tmp/old-page.html', 'utf8')
    .replace(/const WS_PORT = \d+;/, `const WS_PORT = ${WS_PORT};`));
const server = http.createServer((req, res) => {
    if (!req.url.startsWith('/?k=123456')) { res.writeHead(403); res.end('no'); return; }
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Content-Length': page.length });
    res.end(page);
}).listen(PORT, '127.0.0.1');

const profile = '/tmp/edge-legacy-profile';
fs.rmSync(profile, { recursive: true, force: true });
const cdpPort = 19460;
const edge = spawn(EDGE, [
    '--headless=new', `--remote-debugging-port=${cdpPort}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
    '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling',
    `http://127.0.0.1:${PORT}/?k=123456&autostart=1`,
], { stdio: ['ignore', 'ignore', 'ignore'] });

async function target() {
    for (let i = 0; i < 100; i++) {
        try {
            const list = await (await fetch(`http://127.0.0.1:${cdpPort}/json`)).json();
            const t = list.find((x) => x.type === 'page' && x.url.includes(':18789'));
            if (t) return t;
        } catch {}
        await sleep(50);
    }
    throw new Error('no target');
}
const t = await target();
const ws = new WebSocket(t.webSocketDebuggerUrl);
await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
let id = 0; const pending = new Map(); const errors = [];
ws.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { const p = pending.get(m.id); pending.delete(m.id); m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result); }
    else if (m.method === 'Runtime.exceptionThrown') errors.push(m.params.exceptionDetails.text);
    else if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') errors.push(m.params.args.map((a) => a.value ?? a.description).join(' '));
};
const send = (method, params = {}) => new Promise((res, rej) => { const n = ++id; pending.set(n, { res, rej }); ws.send(JSON.stringify({ id: n, method, params })); });
await send('Runtime.enable');
const state = async () => {
    const r = await send('Runtime.evaluate', { expression: `JSON.stringify((() => {
      const v = document.getElementById('screen');
      const b = []; for (let i = 0; i < v.buffered.length; i++) b.push([+v.buffered.start(i).toFixed(3), +v.buffered.end(i).toFixed(3)]);
      return { readyState: v.readyState, ct: v.currentTime, vw: v.videoWidth, vh: v.videoHeight, paused: v.paused, buffered: b,
               hidden: document.getElementById('overlay').classList.contains('hidden'), stats: document.getElementById('stats').textContent,
               title: document.title };
    })())`, returnByValue: true });
    return JSON.parse(r.result.value);
};
await sleep(5000);
const a = await state();
// Generate active screen changes and check playback advances.
execFileSync('swift', [`${ROOT}bench/cursor-activity.swift`, '2'], { stdio: 'ignore' });
await sleep(1200);
const b = await state();
console.log('legacy v1 page on new server, idle:', a);
console.log('legacy v1 page after cursor activity:', b);
console.log('console errors:', errors);
ws.close();
edge.kill('SIGKILL');
server.close();
process.exit(a.readyState >= 2 && a.vw > 0 && a.hidden && b.ct > a.ct && b.buffered.at(-1)?.[1] > a.buffered.at(-1)?.[1] ? 0 : 1);
