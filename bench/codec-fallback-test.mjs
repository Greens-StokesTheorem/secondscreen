// Tests the HEVC -> H.264 fallback handshake in the real WebPage template against
// a mock HTTP/WebSocket server + headless Edge (no virtual display). The mock sends
// a hello with autoCodec and then an init packet carrying a deliberately invalid
// HEVC codec string; an auto host prompts the page to send {"type":"fallback"} and
// re-hello with H.264, while a forced-H.264/old host shows Cannot play video.
import http from 'node:http';
import crypto from 'node:crypto';
import { spawn } from 'node:child_process';
import fs from 'node:fs';

const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const ROOT = new URL('..', import.meta.url).pathname;
const HTTP_PORT = 19496, WS_PORT = 19497, CDP_PORT = 19498;
const base = `http://127.0.0.1:${HTTP_PORT}`;
const jsonOut = process.argv[2] || `${ROOT}bench/results/v2-codec-fallback.json`;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const BAD_HEVC_CODEC = 'hvc1.999.999.L999.FF';

const swift = fs.readFileSync(`${ROOT}Sources/SecondScreen/WebPage.swift`, 'utf8');
const marker = 'private static let template = #"""';
const s0 = swift.indexOf(marker), e0 = swift.indexOf('"""#', s0 + marker.length);
if (s0 < 0 || e0 < 0) throw new Error('could not locate WebPage template');
const template = swift.slice(s0 + marker.length, e0).replace(/^\n/, '').replace(/\n$/, '');
const html = template.replaceAll('__WS_PORT__', String(WS_PORT))
    .replaceAll('__NAME_JSON__', '"MockHEVC"')
    .replaceAll('__CODE_REQUIRED__', 'false')
    .replaceAll('__NUMERIC_CODE__', 'false');

const connections = [];
let connSeq = 0;
let autoCodec = true;
let initCodec = BAD_HEVC_CODEC;

function wsSend(socket, opcode, payload) {
    const len = payload.length;
    let header;
    if (len < 126) header = Buffer.from([0x80 | opcode, len]);
    else if (len < 65536) { header = Buffer.alloc(4); header[0] = 0x80 | opcode; header[1] = 126; header.writeUInt16BE(len, 2); }
    else { header = Buffer.alloc(10); header[0] = 0x80 | opcode; header[1] = 127; header.writeBigUInt64BE(BigInt(len), 2); }
    try { socket.write(Buffer.concat([header, payload])); } catch {}
}
function sendText(conn, obj) { wsSend(conn.socket, 1, Buffer.from(JSON.stringify(obj))); }
function sendBinary(conn, data) { wsSend(conn.socket, 2, Buffer.from(data)); }
function closeConn(conn) { try { wsSend(conn.socket, 8, Buffer.alloc(0)); conn.socket.end(); } catch {} }

function initPacket(codecName) {
    const codec = Buffer.from(codecName, 'utf8');
    const dummyInit = Buffer.from('ftypisom00000000', 'ascii'); // >= 8 bytes; page only needs codec check first
    return Buffer.concat([Buffer.from([0x02, codec.length]), codec, dummyInit]);
}

const httpServer = http.createServer((req, res) => {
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
            let len = buf[1] & 0x7f, off = 2;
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
            let msg; try { msg = JSON.parse(payload.toString('utf8')); } catch { continue; }
            conn.messages.push(msg);
            if (msg.type === 'join') {
                const wasAuto = autoCodec;
                const codecNow = initCodec;
                sendText(conn, { type: 'hello', name: 'MockHEVC', width: 1194, height: 834, fps: 60,
                                 accessCodeRequired: false, codec: codecNow === BAD_HEVC_CODEC ? 'hevc' : 'h264',
                                 autoCodec: wasAuto });
                setTimeout(() => {
                    if (!conn.closed) sendBinary(conn, initPacket(codecNow));
                }, 70);
            } else if (msg.type === 'fallback') {
                autoCodec = false;
                initCodec = 'avc1.640028';
                setTimeout(() => closeConn(conn), 40);
            }
        }
    });
    socket.on('close', () => { conn.closed = true; });
    socket.on('error', () => { conn.closed = true; });
});

let edge = null, ws = null;
const pageErrors = [], steps = [];
try {
    await new Promise((r) => httpServer.listen(HTTP_PORT, '127.0.0.1', r));
    await new Promise((r) => wsServer.listen(WS_PORT, '127.0.0.1', r));
    const profile = '/tmp/edge-codec-fallback-test';
    fs.rmSync(profile, { recursive: true, force: true });
    edge = spawn(EDGE, ['--headless=new', `--remote-debugging-port=${CDP_PORT}`, `--user-data-dir=${profile}`,
        '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
        '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling',
        'about:blank'], { stdio: ['ignore', 'ignore', 'ignore'] });
    let target = null;
    for (let i = 0; i < 100 && !target; i++) {
        try {
            const list = await (await fetch(`http://127.0.0.1:${CDP_PORT}/json`, { signal: AbortSignal.timeout(1000) })).json();
            target = list.find((x) => x.type === 'page');
        } catch {}
        if (!target) await sleep(50);
    }
    if (!target) throw new Error('no CDP target');
    ws = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
    let id = 0; const pending = new Map();
    ws.onmessage = (ev) => {
        const m = JSON.parse(ev.data);
        if (m.id && pending.has(m.id)) {
            const p = pending.get(m.id); pending.delete(m.id);
            m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
        } else if (m.method === 'Runtime.exceptionThrown') pageErrors.push(m.params.exceptionDetails.text);
        else if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') {
            pageErrors.push(m.params.args.map((a) => a.value ?? a.description).join(' '));
        }
    };
    const send = (method, params = {}) => new Promise((res, rej) => {
        const n = ++id; pending.set(n, { res, rej });
        ws.send(JSON.stringify({ id: n, method, params }));
    });
    const evalJs = async (expr) => { try { return (await send('Runtime.evaluate', { expression: expr, returnByValue: true })).result?.value; } catch { return undefined; } };
    await send('Runtime.enable'); await send('Page.enable');
    const state = async () => JSON.parse(await evalJs(`JSON.stringify((()=>{const i=document.getElementById('code-input'),b=document.getElementById('ov-btn');return {overlayHidden:document.getElementById('overlay').classList.contains('hidden'),title:document.getElementById('ov-title').textContent,msg:document.getElementById('ov-msg').textContent,button:b.textContent,buttonHidden:getComputedStyle(b).display==='none',inputHidden:i.classList.contains('hidden'),hudVisible:document.getElementById('hud').classList.contains('visible')};})())`));
    async function waitFor(desc, fn, timeout = 6000) {
        const t0 = performance.now(); let last = null;
        while (performance.now() - t0 < timeout) {
            try { last = await fn(); } catch (e) { last = { ok: false, error: String(e) }; }
            if (last && last.ok) return last;
            await sleep(40);
        }
        throw new Error(`timeout waiting for ${desc}; last=${JSON.stringify(last)}`);
    }
    async function nav() { await send('Page.navigate', { url: base + '/' }); }

    // 1) --codec auto host: unsupported HEVC init -> page requests fallback, host
    //    closes and reconnects with H.264; the overlay returns to Tap to connect.
    autoCodec = true;
    initCodec = BAD_HEVC_CODEC;
    await nav();
    {
        const w = await waitFor('fallback request + switching overlay', async () => {
            const s = await state();
            const f = connections.flatMap((c) => c.messages).find((m) => m.type === 'fallback');
            return f && s.title === 'Switching codec…' && s.msg.includes('reconnecting with H.264') && !s.hudVisible
                ? { ok: true, s, f } : { ok: false, s, f };
        });
        const before = connections.length;
        const second = await waitFor('H.264 reconnect and restored overlay', async () => {
            const s = await state();
            const c2 = connections.length > before ? connections[connections.length - 1] : null;
            const hello2 = c2 && c2.messages.some((m) => m.type === 'join');
            return connections.length >= 2 && s.title === 'SecondScreen' && s.button === 'Tap to connect' &&
                   !s.buttonHidden && !s.overlayHidden && s.inputHidden && !s.hudVisible
                ? { ok: true, s, connections: connections.length, join2: !!hello2 } : { ok: false, s, connections: connections.length };
        });
        steps.push({ step: 'auto-hevc-fallback-requested-and-restored', ok: true,
                     fallbackMessage: w.f, switchingState: w.s, restoredState: second.s, connections: second.connections });
    }

    // 2) Forced-H.264/legacy host (autoCodec false): unsupported codec shows
    //    Cannot play video and must NOT send a fallback request.
    autoCodec = false;
    initCodec = BAD_HEVC_CODEC;
    await nav();
    {
        const w = await waitFor('cannot play overlay without fallback', async () => {
            const s = await state();
            return s.title === 'Cannot play video' && s.msg.includes(BAD_HEVC_CODEC) && s.buttonHidden ? { ok: true, s } : { ok: false, s };
        });
        await sleep(250);
        const fallbackSent = connections.flatMap((c) => c.messages).filter((m) => m.type === 'fallback').length;
        steps.push({ step: 'non-auto-host-shows-error-without-fallback', ok: fallbackSent === 1 && w.s.buttonHidden,
                     state: w.s, totalFallbackMessages: fallbackSent });
    }
    const ok = pageErrors.length === 0 && steps.every((s) => s.ok);
    const results = { ok, steps, pageErrors };
    console.log(JSON.stringify(results, null, 2));
    fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
    process.exitCode = ok ? 0 : 1;
} catch (e) {
    console.error(String(e && e.stack || e));
    console.error(JSON.stringify({ steps, pageErrors }, null, 2));
    process.exitCode = 1;
} finally {
    try { ws?.close(); } catch {}
    try { edge?.kill('SIGKILL'); } catch {}
    httpServer.close(); wsServer.close();
    for (const c of connections) try { c.socket.destroy(); } catch {}
    await sleep(60);
    process.exit(process.exitCode ?? 0);
}
