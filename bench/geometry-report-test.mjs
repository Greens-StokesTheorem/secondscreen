// Tests the viewer page's panel-geometry reporting without creating any virtual
// display: extracts the real WebPage.swift template, serves it from a mock HTTP +
// WebSocket server, and drives headless Edge via CDP device-metrics emulation.
// Verifies: join carries screen.width/height × devicePixelRatio; resize/orientation
// changes send one debounced `geometry` message only when the computed key changes;
// unchanged resizes are ignored; socket reconnect re-reports geometry; URL
// gw/gh/gdpr overrides pin geometry (and are ignored unless all three are present).
import http from 'node:http';
import crypto from 'node:crypto';
import { spawn } from 'node:child_process';
import fs from 'node:fs';

const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const ROOT = new URL('..', import.meta.url).pathname;
const HTTP_PORT = 19493;
const WS_PORT = 19494;
const CDP_PORT = 19495;
const base = `http://127.0.0.1:${HTTP_PORT}`;
const jsonOut = process.argv[2] || `${ROOT}bench/results/v2-geometry-report.json`;
const GOOD_CODE = '482913';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const swift = fs.readFileSync(`${ROOT}Sources/SecondScreen/WebPage.swift`, 'utf8');
const marker = 'private static let template = #"""';
const start = swift.indexOf(marker);
const end = swift.indexOf('"""#', start + marker.length);
if (start < 0 || end < 0) throw new Error('could not locate WebPage template');
const template = swift.slice(start + marker.length, end).replace(/^\n/, '').replace(/\n$/, '');
const html = template
    .replaceAll('__WS_PORT__', String(WS_PORT))
    .replaceAll('__NAME_JSON__', '"GeometryMock"')
    .replaceAll('__CODE_REQUIRED__', 'true')
    .replaceAll('__NUMERIC_CODE__', 'true');

// ───────────── Mock HTTP + WebSocket server ─────────────
const connections = [];
let connSeq = 0;
let nowMs = () => Number(process.hrtime.bigint() / 1000000n);

function wsSend(socket, opcode, payload) {
    const len = payload.length;
    let header;
    if (len < 126) header = Buffer.from([0x80 | opcode, len]);
    else if (len < 65536) {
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
            conn.messages.push({ at: nowMs(), ...msg });
            if (msg.type === 'join' && msg.code === GOOD_CODE) {
                sendText(conn, { type: 'hello', name: 'GeometryMock', width: 2388, height: 1668, fps: 60, accessCodeRequired: true });
            }
        }
    });
    socket.on('close', () => { conn.closed = true; });
    socket.on('error', () => { conn.closed = true; });
});

function closeAll() { for (const c of connections) if (!c.closed) sendClose(c); }
const stepResults = [];
function check(name, ok, details) {
    stepResults.push({ step: name, ok: !!ok, ...details });
    console.error(`[geometry-test] ${name}: ${ok ? 'ok' : 'FAILED'}`);
    if (!ok) throw new Error(`step failed: ${name}: ${JSON.stringify(details)}`);
}
const geoms = (conn) => conn.messages.filter((m) => m.type === 'geometry').map((m) => m.geometry);
const sameGeom = (g, w, h, dpr) => !!g && g.width === w && g.height === h && Math.abs(g.dpr - dpr) < 1e-9;

let edge = null;
let ws = null;
const pageErrors = [];
try {
    await new Promise((res) => httpServer.listen(HTTP_PORT, '127.0.0.1', res));
    await new Promise((res) => wsServer.listen(WS_PORT, '127.0.0.1', res));

    const profile = '/tmp/edge-geometry-report-test';
    fs.rmSync(profile, { recursive: true, force: true });
    edge = spawn(EDGE, [
        '--headless=new', `--remote-debugging-port=${CDP_PORT}`, `--user-data-dir=${profile}`,
        '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
        '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling',
        'about:blank',
    ], { stdio: ['ignore', 'ignore', 'ignore'] });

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
    ws = new WebSocket(t.webSocketDebuggerUrl);
    await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
    let id = 0; const pending = new Map();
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
    const send = (method, params = {}) => new Promise((res, rej) => {
        const n = ++id;
        const timer = setTimeout(() => {
            pending.delete(n);
            rej(new Error(`CDP timeout: ${method}`));
        }, 8000);
        pending.set(n, {
            res: (v) => { clearTimeout(timer); res(v); },
            rej: (e) => { clearTimeout(timer); rej(e); },
        });
        ws.send(JSON.stringify({ id: n, method, params }));
    });
    const evalJs = async (expression) => {
        try {
            const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
            return r.result?.value;
        } catch { return undefined; }
    };
    await send('Runtime.enable');
    await send('Page.enable');

    async function emulate(width, height, dpr, orientation, angle, screenDims) {
        await send('Emulation.setDeviceMetricsOverride', {
            width, height, deviceScaleFactor: dpr, mobile: true,
            screenWidth: screenDims?.w ?? width, screenHeight: screenDims?.h ?? height,
            screenOrientation: { type: orientation, angle },
        });
    }
    async function waitFor(desc, fn, timeoutMs = 6000) {
        const t0 = nowMs();
        let last = null;
        while (nowMs() - t0 < timeoutMs) {
            try { last = await fn(); } catch (e) { last = { error: String(e) }; }
            if (last && last.ok) return last;
            await sleep(35);
        }
        throw new Error(`timeout waiting for ${desc}; last=${JSON.stringify(last)}`);
    }
    async function navigateAndJoin(path) {
        const before = connections.length;
        await send('Page.navigate', { url: base + path });
        return await waitFor(`join after ${path}`, async () => {
            const fresh = connections.slice(before);
            for (const c of fresh) {
                const j = c.messages.find((m) => m.type === 'join');
                if (j) return { ok: true, conn: c, join: j };
            }
            return { ok: false, connections: fresh.length,
                     messages: fresh.map((c) => ({ id: c.id, msgs: c.messages, closed: c.closed })) };
        }, 7000);
    }

    // 1) Initial join reports the emulated panel (1194×834 @2), then stays quiet.
    await emulate(1194, 834, 2, 'landscapePrimary', 90);
    const first = await navigateAndJoin(`/?k=${GOOD_CODE}`);
    await sleep(700);
    check('join-reports-screen-geometry',
        sameGeom(first.join.geometry, 1194, 834, 2) && first.join.width === 1194 && first.join.height === 834 &&
        Math.abs(first.join.dpr - 2) < 1e-9 && geoms(first.conn).length === 0,
        { joinGeometry: first.join.geometry, geometryMessages: geoms(first.conn).length });

    // 2) Synthetic resize/orientation events without an actual dimension change do nothing.
    await evalJs(`(() => { window.dispatchEvent(new Event('resize')); window.dispatchEvent(new Event('orientationchange')); })()`);
    await sleep(650);
    check('unchanged-resize-is-ignored', geoms(first.conn).length === 0, { geometryMessages: geoms(first.conn).length });

    // 3) Rotate to portrait: exactly one debounced geometry message with new dimensions.
    await emulate(834, 1194, 2, 'portraitPrimary', 0);
    const rotateStart = nowMs();
    await waitFor('portrait geometry message', async () => {
        const g = geoms(first.conn).at(-1);
        return sameGeom(g, 834, 1194, 2) ? { ok: true, g } : { ok: false, g };
    });
    const rotateMs = nowMs() - rotateStart;
    await sleep(800);
    const afterRotate = geoms(first.conn);
    const lastRotate = afterRotate.at(-1);
    // CDP emulation can fire a follow-up event with the same key; reportGeometry
    // dedupes by key, so only one geometry message should exist.
    check('rotation-sends-one-debounced-geometry',
        afterRotate.length === 1 && sameGeom(lastRotate, 834, 1194, 2) && rotateMs >= 250 && rotateMs <= 2500,
        { rotateMs, count: afterRotate.length, geometry: lastRotate });

    // 4) Reconnect re-reports the current (rotated) geometry in the new join.
    const beforeReconnect = connections.length;
    const oldId = first.conn.id;
    closeAll();
    const rejoin = await waitFor('reconnect join', async () => {
        const fresh = connections.slice(beforeReconnect);
        for (const c of fresh) {
            const j = c.messages.find((m) => m.type === 'join');
            if (j) return { ok: true, conn: c, join: j };
        }
        return { ok: false, oldClosed: connections.find((c) => c.id === oldId)?.closed };
    }, 5000);
    check('reconnect-reports-current-geometry',
        sameGeom(rejoin.join.geometry, 834, 1194, 2) && rejoin.conn.id !== oldId,
        { oldId, newId: rejoin.conn.id, joinGeometry: rejoin.join.geometry });

    // 5) A DPR change reports the new ratio when a resize event fires (CDP changes
    //    deviceScaleFactor without a window resize event; real tablets keep DPR fixed).
    await emulate(834, 1194, 1.5, 'portraitPrimary', 0);
    await evalJs(`window.dispatchEvent(new Event('resize'))`);
    await waitFor('dpr geometry message', async () => {
        const g = geoms(rejoin.conn).at(-1);
        return sameGeom(g, 834, 1194, 1.5) ? { ok: true, g } : { ok: false, g };
    });
    await sleep(500);
    const dprGeoms = geoms(rejoin.conn);
    check('dpr-change-reports-geometry',
        dprGeoms.length === 1 && sameGeom(dprGeoms[0], 834, 1194, 1.5),
        { count: dprGeoms.length, geometry: dprGeoms.at(-1) });

    // 6) URL overrides pin geometry regardless of the emulated panel/rotation.
    await emulate(1920, 1080, 1, 'landscapePrimary', 90);
    const pinned = await navigateAndJoin(`/?k=${GOOD_CODE}&gw=1389&gh=842&gdpr=2`);
    await emulate(842, 1389, 2, 'portraitPrimary', 0);
    await sleep(900);
    check('url-overrides-pin-geometry',
        sameGeom(pinned.join.geometry, 1389, 842, 2) && geoms(pinned.conn).length === 0,
        { joinGeometry: pinned.join.geometry, geometryMessages: geoms(pinned.conn).length });

    // 7) Without overrides the same panel reports 1389×842 @2 and rotates to 842×1389.
    await emulate(1389, 842, 2, 'landscapePrimary', 90);
    const realPanel = await navigateAndJoin(`/?k=${GOOD_CODE}`);
    await emulate(842, 1389, 2, 'portraitPrimary', 0);
    await waitFor('1389 panel portrait geometry', async () => {
        const g = geoms(realPanel.conn).at(-1);
        return sameGeom(g, 842, 1389, 2) ? { ok: true, g } : { ok: false, g };
    });
    check('arbitrary-panel-rotates-geometry',
        sameGeom(realPanel.join.geometry, 1389, 842, 2) && sameGeom(geoms(realPanel.conn).at(-1), 842, 1389, 2),
        { joinGeometry: realPanel.join.geometry, rotated: geoms(realPanel.conn).at(-1) });

    // 8) Partial override (?gw=&gh= without gdpr) is ignored in favor of the real panel.
    await emulate(1024, 768, 2, 'landscapePrimary', 90);
    const partial = await navigateAndJoin(`/?k=${GOOD_CODE}&gw=1389&gh=842`);
    check('partial-override-is-ignored',
        sameGeom(partial.join.geometry, 1024, 768, 2),
        { joinGeometry: partial.join.geometry });

    // 9) iPad Safari can report screen.width/height in the panel's fixed portrait
    //    order even when the tablet is held landscape (and vice versa). The page
    //    must orient the long/short panel sides from the visible viewport.
    await emulate(1194, 834, 2, 'landscapePrimary', 90, { w: 834, h: 1194 });
    const rawPortrait = await navigateAndJoin(`/?k=${GOOD_CODE}`);
    check('raw-portrait-screen-in-landscape-viewport',
        sameGeom(rawPortrait.join.geometry, 1194, 834, 2),
        { joinGeometry: rawPortrait.join.geometry, rawScreen: '834x1194', viewport: '1194x834' });
    await emulate(834, 1194, 2, 'portraitPrimary', 0, { w: 834, h: 1194 });
    await waitFor('mismatched-screen portrait geometry', async () => {
        const g = geoms(rawPortrait.conn).at(-1);
        return sameGeom(g, 834, 1194, 2) ? { ok: true, g } : { ok: false, g };
    });
    check('mismatched-screen-follows-viewport-rotation',
        sameGeom(geoms(rawPortrait.conn).at(-1), 834, 1194, 2),
        { rotated: geoms(rawPortrait.conn).at(-1) });
    await emulate(834, 1194, 2, 'portraitPrimary', 0, { w: 1194, h: 834 });
    const rawLandscape = await navigateAndJoin(`/?k=${GOOD_CODE}`);
    check('raw-landscape-screen-in-portrait-viewport',
        sameGeom(rawLandscape.join.geometry, 834, 1194, 2),
        { joinGeometry: rawLandscape.join.geometry, rawScreen: '1194x834', viewport: '834x1194' });

    const ok = stepResults.every((s) => s.ok) && pageErrors.length === 0;
    const results = { ok, steps: stepResults, pageErrors };
    console.log(JSON.stringify(results, null, 2));
    fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
    process.exitCode = ok ? 0 : 1;
} catch (error) {
    console.error(String(error && error.stack || error));
    console.error(JSON.stringify({ steps: stepResults, pageErrors }, null, 2));
    process.exitCode = 1;
} finally {
    try { ws?.close(); } catch {}
    try { edge?.kill('SIGKILL'); } catch {}
    httpServer.close();
    wsServer.close();
    for (const c of connections) try { c.socket.destroy(); } catch {}
    await sleep(60);
    process.exit(process.exitCode ?? 0);
}
