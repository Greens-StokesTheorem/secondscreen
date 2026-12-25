// Tests the in-page access-code entry flow (bare URL without ?k=) using the real
// WebPage template extracted from Sources/SecondScreen/WebPage.swift, a minimal mock
// HTTP + WebSocket server (no virtual display needed), and headless Edge over CDP.
// Verifies: bare URL prompts for code without opening a socket; wrong code shows an
// error and stays on the code prompt; correct code joins actively and starts; ?k=
// links still prewarm passively and activate on tap; stale ?k= codes fall back to the
// code prompt; --no-token skips the prompt; numeric vs alphanumeric input modes;
// ?autostart=1 never bypasses a missing code.
import http from 'node:http';
import crypto from 'node:crypto';
import { spawn } from 'node:child_process';
import fs from 'node:fs';

const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const ROOT = new URL('..', import.meta.url).pathname;
const HTTP_PORT = 19490;
const WS_PORT = 19491;
const CDP_PORT = 19492;
const base = `http://127.0.0.1:${HTTP_PORT}`;
const jsonOut = process.argv[2] || `${ROOT}bench/results/v2-code-entry.json`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Extract the inline HTML/JS template from WebPage.swift.
const swift = fs.readFileSync(`${ROOT}Sources/SecondScreen/WebPage.swift`, 'utf8');
const marker = 'private static let template = #"""';
const start = swift.indexOf(marker);
const end = swift.indexOf('"""#', start + marker.length);
if (start < 0 || end < 0) throw new Error('could not locate WebPage template');
const template = swift.slice(start + marker.length, end).replace(/^\n/, '').replace(/\n$/, '');
function pageHtml(codeRequired, numericCode) {
    return template
        .replaceAll('__WS_PORT__', String(WS_PORT))
        .replaceAll('__NAME_JSON__', '"MockScreen"')
        .replaceAll('__CODE_REQUIRED__', String(codeRequired))
        .replaceAll('__NUMERIC_CODE__', String(numericCode));
}

// ───────────── Mock HTTP + WebSocket server ─────────────
const connections = [];
const acceptedCodes = new Set(['482913', 'maple', '']);
let connSeq = 0;

function wsSend(socket, opcode, payload) {
    const len = payload.length;
    let header;
    if (len < 126) {
        header = Buffer.from([0x80 | opcode, len]);
    } else if (len < 65536) {
        header = Buffer.alloc(4);
        header[0] = 0x80 | opcode; header[1] = 126; header.writeUInt16BE(len, 2);
    } else {
        header = Buffer.alloc(10);
        header[0] = 0x80 | opcode; header[1] = 127; header.writeBigUInt64BE(BigInt(len), 2);
    }
    try { socket.write(Buffer.concat([header, payload])); } catch {}
}
function sendText(conn, obj) { wsSend(conn.socket, 1, Buffer.from(JSON.stringify(obj))); }
function sendClose(conn) { try { wsSend(conn.socket, 8, Buffer.alloc(0)); conn.socket.end(); } catch {} }

const httpServer = http.createServer((req, res) => {
    const path = new URL(req.url, base).pathname;
    let html;
    if (path === '/notoken') html = pageHtml(false, false);
    else if (path === '/alpha') html = pageHtml(true, false);
    else html = pageHtml(true, true);
    const body = Buffer.from(html);
    res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Content-Length': body.length, 'Cache-Control': 'no-store' });
    res.end(body);
});
const wsServer = http.createServer((req, res) => { res.writeHead(200); res.end('ws'); });
wsServer.on('upgrade', (req, socket) => {
    const key = req.headers['sec-websocket-key'];
    const accept = crypto.createHash('sha1').update(String(key) + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' +
                 `Sec-WebSocket-Accept: ${accept}\r\n\r\n`);
    const conn = { id: ++connSeq, socket, buffer: Buffer.alloc(0), messages: [], closed: false };
    connections.push(conn);
    socket.on('data', (chunk) => {
        conn.buffer = Buffer.concat([conn.buffer, chunk]);
        for (;;) {
            const buf = conn.buffer;
            if (buf.length < 2) return;
            const opcode = buf[0] & 0x0f;
            const masked = (buf[1] & 0x80) !== 0;
            let len = buf[1] & 0x7f;
            let off = 2;
            if (len === 126) { if (buf.length < 4) return; len = buf.readUInt16BE(2); off = 4; }
            else if (len === 127) { if (buf.length < 10) return; len = Number(buf.readBigUInt64BE(2)); off = 10; }
            let mask = null;
            if (masked) { if (buf.length < off + 4) return; mask = buf.subarray(off, off + 4); off += 4; }
            if (buf.length < off + len) return;
            const payload = Buffer.from(buf.subarray(off, off + len));
            if (mask) for (let i = 0; i < payload.length; i++) payload[i] ^= mask[i % 4];
            conn.buffer = buf.subarray(off + len);
            if (opcode === 8) { conn.closed = true; try { socket.end(); } catch {} return; }
            if (opcode === 9) { wsSend(socket, 10, payload); continue; }
            if (opcode !== 1) continue;
            let msg;
            try { msg = JSON.parse(payload.toString('utf8')); } catch { continue; }
            conn.messages.push(msg);
            if (msg.type === 'join') {
                if (acceptedCodes.has(String(msg.code ?? ''))) {
                    sendText(conn, { type: 'hello', name: 'MockScreen', width: 2388, height: 1668, fps: 60, accessCodeRequired: true });
                } else {
                    sendText(conn, { type: 'error', message: 'Invalid access code' });
                    setTimeout(() => sendClose(conn), 40);
                }
            }
        }
    });
    socket.on('close', () => { conn.closed = true; });
    socket.on('error', () => { conn.closed = true; });
});
setInterval(() => {
    for (const conn of connections) if (!conn.closed) sendText(conn, { type: 'keepalive' });
}, 1000);

await new Promise((res) => httpServer.listen(HTTP_PORT, '127.0.0.1', res));
await new Promise((res) => wsServer.listen(WS_PORT, '127.0.0.1', res));

// ───────────── Headless Edge + CDP ─────────────
const profile = '/tmp/edge-code-entry-test';
fs.rmSync(profile, { recursive: true, force: true });
const edge = spawn(EDGE, [
    '--headless=new', `--remote-debugging-port=${CDP_PORT}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
    '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling',
    'about:blank',
], { stdio: ['ignore', 'ignore', 'ignore'] });
process.on('exit', () => {
    try { edge.kill('SIGKILL'); } catch {}
    try { httpServer.close(); } catch {}
    try { wsServer.close(); } catch {}
    for (const c of connections) { try { c.socket.destroy(); } catch {} }
});

async function target() {
    for (let i = 0; i < 100; i++) {
        try {
            const r = await fetch(`http://127.0.0.1:${CDP_PORT}/json`, { signal: AbortSignal.timeout(1000) });
            const list = await r.json();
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
    try {
        const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
        return r.result?.value;
    } catch { return undefined; }
};
await send('Runtime.enable');
await send('Page.enable');

async function pageState() {
    const text = await evalJs(`JSON.stringify((() => {
      const input = document.getElementById('code-input');
      const btn = document.getElementById('ov-btn');
      return {
        overlayHidden: document.getElementById('overlay').classList.contains('hidden'),
        title: document.getElementById('ov-title').textContent,
        msg: document.getElementById('ov-msg').textContent,
        button: btn.textContent,
        buttonHidden: btn.style.display === 'none' || getComputedStyle(btn).display === 'none',
        hint: document.getElementById('ov-hint').textContent,
        inputHidden: input.classList.contains('hidden'),
        inputValue: input.value,
        inputMode: input.inputMode,
        hudVisible: document.getElementById('hud').classList.contains('visible'),
        docTitle: document.title,
      };
    })())`);
    return text ? JSON.parse(text) : null;
}
async function waitFor(desc, fn, timeoutMs = 6000) {
    const t0 = performance.now();
    let last = null;
    while (performance.now() - t0 < timeoutMs) {
        try { last = await fn(); } catch (e) { last = { error: String(e) }; }
        if (last && last.ok) return last;
        await sleep(40);
    }
    throw new Error(`timeout waiting for ${desc}; last=${JSON.stringify(last)}`);
}
async function navigate(path) {
    await send('Page.navigate', { url: base + path });
    // Wait for the new document to be ready and our overlay DOM to exist.
    await waitFor(`page load ${path}`, async () => {
        const ready = await evalJs(`document.readyState === 'complete' && !!document.getElementById('code-input')`);
        return ready ? { ok: true } : null;
    });
}
async function setInputAndSubmit(code) {
    await evalJs(`(() => {
      const i = document.getElementById('code-input');
      i.value = ${JSON.stringify(code)};
      document.getElementById('ov-btn').click();
    })()`);
}
async function clickButton() {
    await evalJs(`document.getElementById('ov-btn').click()`);
}
const joins = () => connections.flatMap((c) => c.messages.filter((m) => m.type === 'join').map((m) => ({ conn: c.id, ...m })));
const activations = () => connections.flatMap((c) => c.messages.filter((m) => m.type === 'activate').map(() => c.id));

const steps = [];
function record(name, details, ok) {
    steps.push({ step: name, ok: !!ok, ...details });
    if (!ok) throw new Error(`step failed: ${name}: ${JSON.stringify(details)}`);
}

// 1) Bare URL: code prompt shown, no WebSocket opened, numeric keypad for digit codes.
await navigate('/');
{
    const w = await waitFor('initial code prompt', async () => {
        const s = await pageState();
        return s && !s.overlayHidden && !s.inputHidden && s.button === 'Connect' && s.title === 'SecondScreen' && !s.hudVisible
            ? { ok: true, s } : { ok: false, s };
    });
    await sleep(350);
    record('bare-url-prompts-for-code', { state: w.s, connections: connections.length },
        connections.length === 0 && w.s.inputMode === 'numeric' && w.s.hint.includes('menu-bar'));
}

// 2) Wrong code: error shown, code prompt stays, prefilled and selected, no reconnect.
await setInputAndSubmit('000000');
{
    const w = await waitFor('wrong code error prompt', async () => {
        const s = await pageState();
        return s && s.title === 'Access code required' && s.msg.includes('Invalid access code') &&
            !s.inputHidden && s.inputValue === '000000' && s.button === 'Connect' && !s.buttonHidden && !s.hudVisible
            ? { ok: true, s } : { ok: false, s };
    });
    await sleep(700);
    const j = joins();
    record('wrong-code-shows-code-prompt', { state: w.s, joins: j, connections: connections.length },
        j.length === 1 && j[0].code === '000000' && j[0].passive === false && connections.length === 1);
}

// 3) Correct code from the prompt: active join, overlay hides, HUD shows, saved.
await setInputAndSubmit('482913');
{
    const w = await waitFor('correct code joins actively', async () => {
        const s = await pageState();
        const j = joins();
        const last = j.at(-1);
        return last && last.code === '482913' && last.passive === false && s && s.overlayHidden && s.hudVisible && s.docTitle === 'MockScreen'
            ? { ok: true, s, last } : { ok: false, s, last };
    });
    const saved = await evalJs(`localStorage.getItem('secondscreen.accessCode')`);
    if (saved !== '482913') throw new Error('wrong code was saved? ' + saved);
    record('correct-code-joins-and-starts', { state: w.s, join: w.last, docTitle: w.s.docTitle, saved },
        w.s.hudVisible && w.s.overlayHidden && w.s.docTitle === 'MockScreen' && saved === '482913');
}

// 4) Reopening the bare URL uses the saved code: passive prewarm, no prompt.
{
    const before = connections.length;
    await navigate('/');
    const w = await waitFor('saved code auto-joins passively', async () => {
        const s = await pageState();
        const mine = connections.slice(before).flatMap((c) => c.messages.filter((m) => m.type === 'join').map((m) => ({ conn: c.id, ...m })));
        const j = mine[0];
        return j && j.code === '482913' && j.passive === true && s && !s.overlayHidden && s.inputHidden &&
            s.button === 'Tap to connect' && !s.buttonHidden && !s.hudVisible
            ? { ok: true, s, j } : { ok: false, s, j };
    });
    record('saved-code-auto-prewarms', { state: w.s, join: w.j },
        w.j.code === '482913' && w.j.passive === true && w.s.inputHidden && w.s.button === 'Tap to connect');
}

// 5) Existing ?k= link: passive prewarm (no code prompt), tap activates.
const beforeTokenLink = connections.length;
await navigate('/?k=482913');
{
    const before = beforeTokenLink;
    const w = await waitFor('token link passive prewarm', async () => {
        const s = await pageState();
        const mine = connections.slice(before).flatMap((c) => c.messages.filter((m) => m.type === 'join').map((m) => ({ conn: c.id, ...m })));
        const j = mine[0];
        return j && j.code === '482913' && j.passive === true && s && !s.overlayHidden && s.inputHidden &&
            s.button === 'Tap to connect' && !s.buttonHidden ? { ok: true, s, j } : { ok: false, s, j };
    });
    await clickButton();
    const active = await waitFor('tap activates passive socket', async () => {
        const acts = activations();
        const s = await pageState();
        return acts.length > 0 && s && s.overlayHidden && s.hudVisible ? { ok: true, s, acts } : { ok: false, s, acts };
    });
    record('token-link-prewarm-and-tap', { state: w.s, join: w.j, activations: active.acts },
        w.j.code === '482913' && w.j.passive === true && active.s.hudVisible && active.acts.includes(w.j.conn));
}

// 5) Stale ?k= link: rejected code falls back to code prompt, then a new code works.
await navigate('/?k=000000');
{
    const w = await waitFor('stale token shows code prompt', async () => {
        const s = await pageState();
        const j = joins().filter((x) => x.code === '000000');
        return j.length > 0 && s && s.title === 'Access code required' && s.msg.includes('Invalid access code') &&
            !s.inputHidden && s.inputValue === '000000' ? { ok: true, s, joins: j } : { ok: false, s, joins: j };
    });
    await setInputAndSubmit('482913');
    const active = await waitFor('new code after stale token', async () => {
        const s = await pageState();
        const last = joins().at(-1);
        return last && last.code === '482913' && last.passive === false && s && s.overlayHidden && s.hudVisible
            ? { ok: true, s, last } : { ok: false, s, last };
    });
    record('stale-token-falls-back-to-code-entry', { errorState: w.s, join: active.last },
        active.s.overlayHidden && active.last.code === '482913');
}

// 6b) A stale *saved* code is also rejected back to the prompt and cleared.
{
    await evalJs(`localStorage.setItem('secondscreen.accessCode', '000000')`);
    const before = connections.length;
    await navigate('/');
    const w = await waitFor('stale saved code prompts', async () => {
        const s = await pageState();
        const mine = connections.slice(before).flatMap((c) => c.messages.filter((m) => m.type === 'join').map((m) => ({ conn: c.id, ...m })));
        const j = mine[0];
        return j && j.code === '000000' && s && s.title === 'Access code required' && !s.inputHidden &&
            s.inputValue === '000000' && !s.hudVisible ? { ok: true, s, j } : { ok: false, s, j };
    });
    const savedAfterError = await evalJs(`localStorage.getItem('secondscreen.accessCode')`);
    await setInputAndSubmit('482913');
    await waitFor('new code after stale saved code', async () => {
        const s = await pageState();
        const last = joins().at(-1);
        return last && last.code === '482913' && last.passive === false && s && s.overlayHidden && s.hudVisible
            ? { ok: true, s, last } : { ok: false, s, last };
    });
    record('stale-saved-code-cleared', { errorState: w.s, savedAfterError },
        savedAfterError === null && w.s.title === 'Access code required');
}

// 7) Alphanumeric access code: full keyboard input mode and code acceptance.
await evalJs(`localStorage.clear()`);
await navigate('/alpha');
{
    const w = await waitFor('alpha code prompt', async () => {
        const s = await pageState();
        return s && !s.overlayHidden && !s.inputHidden && s.button === 'Connect' && s.inputMode === 'text'
            ? { ok: true, s } : { ok: false, s };
    });
    await setInputAndSubmit('maple');
    const active = await waitFor('alpha code accepted', async () => {
        const s = await pageState();
        const last = joins().at(-1);
        return last && last.code === 'maple' && last.passive === false && s && s.overlayHidden && s.hudVisible
            ? { ok: true, s, last } : { ok: false, s, last };
    });
    record('alphanumeric-code-entry', { state: w.s, join: active.last }, active.s.overlayHidden);
}

// 8) ?autostart=1 must not bypass a missing code; submitting still starts actively.
await evalJs(`localStorage.clear()`);
await navigate('/?autostart=1');
{
    const before = connections.length;
    const w = await waitFor('autostart still asks for code', async () => {
        const s = await pageState();
        return s && !s.overlayHidden && !s.inputHidden && s.button === 'Connect' ? { ok: true, s } : { ok: false, s };
    });
    await sleep(350);
    if (connections.length !== before) throw new Error('autostart opened a socket without a code');
    await setInputAndSubmit('482913');
    const active = await waitFor('autostart after code entry', async () => {
        const s = await pageState();
        const last = joins().at(-1);
        return last && last.code === '482913' && last.passive === false && s && s.overlayHidden && s.hudVisible
            ? { ok: true, s, last } : { ok: false, s, last };
    });
    record('autostart-does-not-bypass-code', { promptState: w.s, join: active.last },
        connections.length > before && active.s.overlayHidden);
}

// 9) --no-token host: no code prompt; passive prewarm with an empty code as before.
await navigate('/notoken');
{
    const before = connections.length;
    const w = await waitFor('no-token page prewarms without prompt', async () => {
        const s = await pageState();
        const mine = connections.slice(before).flatMap((c) => c.messages.filter((m) => m.type === 'join').map((m) => ({ conn: c.id, ...m })));
        const j = mine[0];
        return j && j.code === '' && j.passive === true && s && !s.overlayHidden && s.inputHidden &&
            s.button === 'Tap to connect' && !s.buttonHidden ? { ok: true, s, j } : { ok: false, s, j };
    });
    record('no-token-skips-code-prompt', { state: w.s, join: w.j }, w.j.code === '' && w.s.inputHidden);
}

const ok = pageErrors.length === 0 && steps.every((s) => s.ok);
const results = { ok, steps, pageErrors };
console.log(JSON.stringify(results, null, 2));
fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
ws.close();
edge.kill('SIGKILL');
httpServer.close();
wsServer.close();
process.exit(ok ? 0 : 1);

