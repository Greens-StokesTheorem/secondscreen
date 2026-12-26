// Controlled live test for in-process same-geometry fps changes (manual low-impact
// toggle + automatic Low Power/thermal conditions) and geometry-expanding restarts.
// Requires no other SecondScreen running; creates test virtual displays on alternate
// ports/identity and cleans them up before exiting.
//
// Phase 2 usage:
//   swift build -c release
//   node bench/inprocess-fps-test.mjs .build/release/SecondScreen bench/results/10wh-inprocess-fps-after.json
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';

const ROOT = new URL('..', import.meta.url).pathname;
const binary = process.argv[2] || `${ROOT}.build/release/SecondScreen`;
const jsonOut = process.argv[3] || `${ROOT}bench/results/10wh-inprocess-fps-after.json`;
const LOG = '/tmp/inprocess-fps.log';
const GEOM_LOG = '/tmp/inprocess-fps-geometry.log';
const CONDITIONS = '/tmp/inprocess-fps-conditions';
const PORT = 18797, WS_PORT = 18798, CODE = '123456';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const sleepms = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
const readLog = (path = LOG) => { try { return fs.readFileSync(path, 'utf8'); } catch { return ''; } };
const count = (text, needle) => text.split(needle).length - 1;
const since = (path, from) => readLog(path).slice(from);
const mark = (path = LOG) => readLog(path).length;
const displayIds = (text) => [...text.matchAll(/virtual display created: id=(\d+)/g)].map((m) => m[1]);
const tailAfterLastStart = (text) => {
    const i = text.lastIndexOf('SecondScreen starting');
    return i >= 0 ? text.slice(i) : '';
};
function waitFor(path, desc, pred, timeout = 12000, from = 0) {
    const t0 = Date.now();
    while (Date.now() - t0 < timeout) {
        const delta = readLog(path).slice(from);
        if (pred(delta, readLog(path))) return { ms: Date.now() - t0, delta, text: readLog(path) };
        sleepms(5);
    }
    throw new Error(`timeout waiting for ${desc}; lastLog=${tailAfterLastStart(readLog(path)).slice(-1600)}`);
}
async function health(port = PORT) {
    try {
        return (await (await fetch(`http://127.0.0.1:${port}/healthz`, { signal: AbortSignal.timeout(800) })).text()).trim();
    } catch {
        return null;
    }
}
function assert(cond, msg) { if (!cond) throw new Error('assert failed: ' + msg); }

function spawnHost({ log, name, width, height, scale, extra = [] }) {
    try { fs.unlinkSync(log); } catch {}
    fs.writeFileSync(CONDITIONS, 'nominal\n');
    return spawn(binary, [
        '--access-code', CODE, '--http-port', String(PORT), '--ws-port', String(WS_PORT), '--name', name,
        '--no-arrange', '--no-auto-size', '--width', String(width), '--height', String(height), '--scale', String(scale),
        ...extra,
    ], {
        env: {
            ...process.env,
            SECONDSCREEN_NO_UI: '1',
            SECONDSCREEN_LOG: log,
            SECONDSCREEN_VIRTUAL_SERIAL: '19',
            SECONDSCREEN_TEST_HOOKS: '1',
            SECONDSCREEN_TEST_CONDITIONS_FILE: CONDITIONS,
        },
        stdio: ['ignore', 'ignore', 'ignore'],
    });
}

function connectActiveViewer() {
    return new Promise((resolve, reject) => {
        const state = {
            ws: null, hello: null, init: false, frames: 0, keyframes: 0,
            closed: false, error: null,
        };
        const ws = new WebSocket(`ws://127.0.0.1:${WS_PORT}/`);
        ws.binaryType = 'arraybuffer';
        state.ws = ws;
        let opened = false;
        const timer = setTimeout(() => {
            try { ws.close(); } catch {}
            reject(new Error('active viewer connect timeout'));
        }, 6000);
        ws.onopen = () => {
            opened = true;
            ws.send(JSON.stringify({ type: 'join', code: CODE, width: 1194, height: 834, dpr: 2, ua: 'inprocess-test' }));
        };
        ws.onmessage = (ev) => {
            if (typeof ev.data === 'string') {
                try {
                    const msg = JSON.parse(ev.data);
                    if (msg.type === 'hello') state.hello = msg;
                } catch {}
                return;
            }
            const bytes = new Uint8Array(ev.data);
            if (bytes[0] === 2) state.init = true;
            if (bytes[0] === 3) {
                state.frames++;
                if (bytes[1] === 1) state.keyframes++;
            }
            if (opened && state.hello && state.init && state.keyframes > 0) {
                clearTimeout(timer);
                resolve(state);
            }
        };
        ws.onerror = () => {
            state.error = 'ws error';
            if (!opened) { clearTimeout(timer); reject(new Error('active viewer ws error')); }
        };
        ws.onclose = () => { state.closed = true; };
    });
}

/// Opens a passive WebSocket before a toggle (handshake done off the measured
/// path), then `requestHello()` sends join and resolves with the `hello` message.
async function openPassiveHelloProbe() {
    const ws = new WebSocket(`ws://127.0.0.1:${WS_PORT}/`);
    ws.binaryType = 'arraybuffer';
    await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error('hello probe open timeout')), 3000);
        ws.onopen = () => { clearTimeout(timer); resolve(); };
        ws.onerror = () => { clearTimeout(timer); reject(new Error('hello probe open error')); };
    });
    let resolveHello, rejectHello;
    const helloPromise = new Promise((resolve, reject) => { resolveHello = resolve; rejectHello = reject; });
    ws.onmessage = (ev) => {
        if (typeof ev.data !== 'string') return;
        try {
            const msg = JSON.parse(ev.data);
            if (msg.type === 'hello') resolveHello(msg);
        } catch {}
    };
    ws.onerror = () => rejectHello(new Error('hello probe ws error'));
    return {
        requestHello() {
            ws.send(JSON.stringify({
                type: 'join', code: CODE, width: 1194, height: 834, dpr: 2, ua: 'inprocess-probe', passive: true,
            }));
            return helloPromise;
        },
        close() { try { ws.close(); } catch {} },
    };
}

async function stopHost(host) {
    if (!host) return;
    try { host.kill('SIGTERM'); } catch {}
    await Promise.race([
        new Promise((res) => host.once('exit', res)),
        sleep(1500),
    ]);
    try { host.kill('SIGKILL'); } catch {}
    await sleep(400);
}

const results = { binary, startedAt: new Date().toISOString(), steps: [] };
let host = null;
try {
    if (execSync('pgrep -x SecondScreen || true', { encoding: 'utf8' }).trim()) {
        throw new Error('another SecondScreen instance is running; refusing to run live test');
    }

    // ---- Case A: same-geometry 1194x834@2 toggles stay in-process ----
    host = spawnHost({
        log: LOG, name: 'InProcessProbe', width: 1194, height: 834, scale: 2,
        extra: ['--codec', 'auto', '--stream-scale', '0.5'],
    });
    const pid = host.pid;
    results.pid = pid;

    const initial = waitFor(LOG, 'initial HEVC 60Hz startup + warm anchor', (t) =>
        t.includes('virtual display created: id=') && t.includes('2388x1668 px @60Hz') &&
        t.includes('HEVC encoder ready: 1194x834 @60Hz, target 4 Mb/s, hardware, real-time') &&
        t.includes('capture started for display') && t.includes('1194x834 @60Hz') &&
        t.includes('capture running') && t.includes('warm anchor cached'));
    const initialText = readLog(LOG);
    const displayId = displayIds(initialText)[0];
    const starts0 = count(initialText, 'SecondScreen starting');
    assert(displayId, 'initial virtual display id present');
    assert(starts0 === 1, `expected 1 initial process start, got ${starts0}`);
    results.health = await health();
    results.displayId = displayId;
    results.steps.push({
        step: 'initial-60hz-0.5-stream', ms: initial.ms, starts: starts0, displayId,
        health: results.health,
    });

    // Keep one active WebSocket viewer connected across all same-geometry rate changes.
    const viewer = await connectActiveViewer();
    assert(viewer.hello && viewer.hello.fps === 60, 'initial hello reports 60 fps');
    waitFor(LOG, 'active viewer connected and live mode ready', (t) =>
        t.includes('live mode on (warm anchor ready)') &&
        /client active .* — 1 active/.test(t), 3000);
    await sleep(50);
    const viewerFrames0 = viewer.frames;

    // 1) Manual low-impact ON via SIGUSR1 (same handler as the menu-bar toggle).
    //    Main-thread immediate path (config/pipeline/hub/menu/encoder/hello) must
    //    complete <100 ms; blocking display refresh + capture update complete async.
    var m = mark(LOG);
    const helloProbeOn = await openPassiveHelloProbe();
    var t0 = Date.now();
    process.kill(pid, 'SIGUSR1');
    var imm = waitFor(LOG, 'low-impact on immediate in-process @30', (d) =>
        d.includes('low-impact mode on — effective 30 fps') &&
        d.includes('frame rate updated in-process: 60 → 30 fps') &&
        d.includes('low-impact cap: 30 fps (requested 60) — low-impact mode') &&
        d.includes('pipeline frame rate → 30 fps') &&
        d.includes('stream server frame rate → 30 fps') &&
        d.includes('1 active viewer(s) unchanged') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @30Hz (was 60Hz)'), 2000, m);
    let immediateMs = Date.now() - t0;
    assert(immediateMs < 100, `low-impact ON immediate path took ${immediateMs}ms (want <100ms)`);
    const helloOn = await helloProbeOn.requestHello();
    const helloOnMs = Date.now() - t0;
    helloProbeOn.close();
    assert(helloOn.fps === 30, 'hello reports 30 fps after low-impact ON');
    assert(helloOnMs < 100, `low-impact ON hello took ${helloOnMs}ms (want <100ms)`);
    var done = waitFor(LOG, 'low-impact on display+capture async @30Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('1194x834 pt -> 2388x1668 px @30Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @30Hz`), 2500, m);
    const displayCaptureOnMs = Date.now() - t0;
    assert(displayCaptureOnMs < 2000, `low-impact ON display+capture took ${displayCaptureOnMs}ms (want <2s)`);
    await sleep(120);
    let delta = since(LOG, m);
    assert(count(readLog(LOG), 'SecondScreen starting') === starts0, 'in-process low-impact ON must not re-exec');
    assert(displayIds(delta).length === 0, 'in-process low-impact ON must not recreate the display');
    assert(!delta.includes('reconfiguring ('), 'in-process low-impact ON must not log reconfiguring');
    assert(!viewer.closed, 'active viewer must stay connected across low-impact ON');
    assert(delta.indexOf(`capture frame rate updated: display ${displayId} at 1194x834 @30Hz`) <
           delta.indexOf(`virtual display refresh updated: id=${displayId}`),
           'capture stream interval must update before display refresh is applied');
    assert((await health()) === 'ok 1194x834@2', 'health unchanged after low-impact ON');
    results.steps.push({
        step: 'inprocess-low-impact-on', ms: displayCaptureOnMs, immediateMs, helloMs: helloOnMs,
        displayCaptureMs: displayCaptureOnMs, starts: count(readLog(LOG), 'SecondScreen starting'),
        displayId, viewerFrames: viewer.frames,
    });

    // 2) Manual low-impact OFF via SIGUSR1 -> back to 60 fps in the same process.
    m = mark(LOG);
    const helloProbeOff = await openPassiveHelloProbe();
    t0 = Date.now();
    process.kill(pid, 'SIGUSR1');
    imm = waitFor(LOG, 'low-impact off immediate in-process @60', (d) =>
        d.includes('low-impact mode off — effective 60 fps') &&
        d.includes('frame rate updated in-process: 30 → 60 fps') &&
        d.includes('frame rate cap cleared — restoring 60 fps') &&
        d.includes('pipeline frame rate → 60 fps') &&
        d.includes('stream server frame rate → 60 fps') &&
        d.includes('1 active viewer(s) unchanged') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @60Hz (was 30Hz)'), 2000, m);
    immediateMs = Date.now() - t0;
    assert(immediateMs < 100, `low-impact OFF immediate path took ${immediateMs}ms (want <100ms)`);
    const helloOff = await helloProbeOff.requestHello();
    const helloOffMs = Date.now() - t0;
    helloProbeOff.close();
    assert(helloOff.fps === 60, 'hello reports 60 fps after low-impact OFF');
    assert(helloOffMs < 100, `low-impact OFF hello took ${helloOffMs}ms (want <100ms)`);
    done = waitFor(LOG, 'low-impact off display+capture async @60Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('1194x834 pt -> 2388x1668 px @60Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @60Hz`), 2500, m);
    const displayCaptureOffMs = Date.now() - t0;
    assert(displayCaptureOffMs < 2000, `low-impact OFF display+capture took ${displayCaptureOffMs}ms (want <2s)`);
    await sleep(120);
    delta = since(LOG, m);
    assert(count(readLog(LOG), 'SecondScreen starting') === starts0, 'in-process low-impact OFF must not re-exec');
    assert(displayIds(delta).length === 0, 'in-process low-impact OFF must not recreate the display');
    assert(!delta.includes('reconfiguring ('), 'in-process low-impact OFF must not log reconfiguring');
    assert(!viewer.closed, 'active viewer must stay connected across low-impact OFF');
    assert(delta.indexOf(`capture frame rate updated: display ${displayId} at 1194x834 @60Hz`) <
           delta.indexOf(`virtual display refresh updated: id=${displayId}`),
           'capture stream interval must update before display refresh (30->60)');
    assert((await health()) === 'ok 1194x834@2', 'health unchanged after low-impact OFF');
    results.steps.push({
        step: 'inprocess-low-impact-off', ms: displayCaptureOffMs, immediateMs, helloMs: helloOffMs,
        displayCaptureMs: displayCaptureOffMs, starts: count(readLog(LOG), 'SecondScreen starting'),
        displayId, viewerFrames: viewer.frames,
    });

    // 3) Automatic Low Power Mode -> 30 fps in-process; thermal reason switch while
    //    already capped only updates the cap reason without any rate change.
    fs.writeFileSync(CONDITIONS, 'lowPower\n');
    m = mark(LOG);
    const helloProbeLp = await openPassiveHelloProbe();
    t0 = Date.now();
    process.kill(pid, 'SIGUSR2');
    imm = waitFor(LOG, 'Low Power immediate in-process @30', (d) =>
        d.includes('adaptive frame rate → 30 fps (Low Power Mode)') &&
        d.includes('frame rate updated in-process: 60 → 30 fps') &&
        d.includes('low-impact cap: 30 fps (requested 60) — Low Power Mode') &&
        d.includes('pipeline frame rate → 30 fps') &&
        d.includes('stream server frame rate → 30 fps') &&
        d.includes('1 active viewer(s) unchanged') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @30Hz (was 60Hz)'), 2000, m);
    immediateMs = Date.now() - t0;
    assert(immediateMs < 100, `Low Power immediate path took ${immediateMs}ms (want <100ms)`);
    const helloLp = await helloProbeLp.requestHello();
    const helloLpMs = Date.now() - t0;
    helloProbeLp.close();
    assert(helloLp.fps === 30, 'hello reports 30 fps in Low Power Mode');
    assert(helloLpMs < 100, `Low Power hello took ${helloLpMs}ms (want <100ms)`);
    done = waitFor(LOG, 'Low Power display+capture async @30Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('1194x834 pt -> 2388x1668 px @30Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @30Hz`), 2500, m);
    const displayCaptureLpMs = Date.now() - t0;
    assert(displayCaptureLpMs < 2000, `Low Power display+capture took ${displayCaptureLpMs}ms (want <2s)`);
    await sleep(120);
    delta = since(LOG, m);
    assert(count(readLog(LOG), 'SecondScreen starting') === starts0, 'Low Power change must not re-exec');
    assert(displayIds(delta).length === 0, 'Low Power change must not recreate the display');
    assert(!viewer.closed, 'active viewer must stay connected across Low Power change');
    results.steps.push({
        step: 'inprocess-auto-low-power-on', ms: displayCaptureLpMs, immediateMs, helloMs: helloLpMs,
        displayCaptureMs: displayCaptureLpMs, starts: count(readLog(LOG), 'SecondScreen starting'),
        displayId,
    });

    fs.writeFileSync(CONDITIONS, 'thermalHot\n');
    m = mark(LOG);
    process.kill(pid, 'SIGUSR2');
    const thermalWait = waitFor(LOG, 'thermal reason update without rate change', (d) =>
        d.includes('adaptive conditions: 30 fps (thermal pressure)'), 3000, m);
    await sleep(250);
    delta = since(LOG, m);
    assert(count(readLog(LOG), 'SecondScreen starting') === starts0, 'thermal while capped must not re-exec');
    assert(!delta.includes('frame rate updated in-process'), 'thermal reason switch must not apply a rate change');
    assert(!delta.includes('virtual display refresh updated'), 'thermal reason switch must not touch display');
    results.steps.push({ step: 'auto-thermal-while-capped-no-restart', ms: thermalWait.ms });

    // 4) Back to nominal -> 60 fps in-process.
    fs.writeFileSync(CONDITIONS, 'nominal\n');
    m = mark(LOG);
    const helloProbeNominal = await openPassiveHelloProbe();
    t0 = Date.now();
    process.kill(pid, 'SIGUSR2');
    imm = waitFor(LOG, 'nominal immediate in-process @60', (d) =>
        d.includes('adaptive frame rate → 60 fps') &&
        d.includes('frame rate updated in-process: 30 → 60 fps') &&
        d.includes('frame rate cap cleared — restoring 60 fps') &&
        d.includes('pipeline frame rate → 60 fps') &&
        d.includes('stream server frame rate → 60 fps') &&
        d.includes('1 active viewer(s) unchanged') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @60Hz (was 30Hz)'), 2000, m);
    immediateMs = Date.now() - t0;
    assert(immediateMs < 100, `nominal restore immediate path took ${immediateMs}ms (want <100ms)`);
    const helloNominal = await helloProbeNominal.requestHello();
    const helloNominalMs = Date.now() - t0;
    helloProbeNominal.close();
    assert(helloNominal.fps === 60, 'hello reports 60 fps after nominal restore');
    assert(helloNominalMs < 100, `nominal restore hello took ${helloNominalMs}ms (want <100ms)`);
    done = waitFor(LOG, 'nominal display+capture async @60Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('1194x834 pt -> 2388x1668 px @60Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @60Hz`), 2500, m);
    const displayCaptureNominalMs = Date.now() - t0;
    assert(displayCaptureNominalMs < 2000, `nominal display+capture took ${displayCaptureNominalMs}ms (want <2s)`);
    await sleep(120);
    delta = since(LOG, m);
    assert(count(readLog(LOG), 'SecondScreen starting') === starts0, 'nominal restore must not re-exec');
    assert(displayIds(delta).length === 0, 'nominal restore must not recreate the display');
    assert(!viewer.closed, 'active viewer must stay connected across nominal restore');
    results.steps.push({
        step: 'inprocess-auto-nominal-restored', ms: displayCaptureNominalMs,
        immediateMs, helloMs: helloNominalMs, displayCaptureMs: displayCaptureNominalMs,
        starts: count(readLog(LOG), 'SecondScreen starting'), displayId,
    });

    // 4b) Rapid 60 -> 30 -> 60 toggle: immediate updates both land, background
    //     capture/display coalescing converges on the final 60Hz target without re-exec.
    m = mark(LOG);
    const helloProbeRapid = await openPassiveHelloProbe();
    t0 = Date.now();
    process.kill(pid, 'SIGUSR1');
    const rapidOn = waitFor(LOG, 'rapid toggle on immediate', (d) =>
        d.includes('low-impact mode on — effective 30 fps') &&
        d.includes('frame rate updated in-process: 60 → 30 fps') &&
        d.includes('stream server frame rate → 30 fps') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @30Hz (was 60Hz)'), 2000, m);
    const rapidOnMs = Date.now() - t0;
    const t1 = Date.now();
    process.kill(pid, 'SIGUSR1');
    const rapidOff = waitFor(LOG, 'rapid toggle off immediate', (d) =>
        d.includes('low-impact mode off — effective 60 fps') &&
        d.includes('frame rate updated in-process: 30 → 60 fps') &&
        d.includes('stream server frame rate → 60 fps') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @60Hz (was 30Hz)'), 2000, m);
    const rapidOffMs = Date.now() - t1;
    assert(rapidOnMs < 100 && rapidOffMs < 100,
           `rapid toggle immediate paths took ${rapidOnMs}/${rapidOffMs}ms (want <100ms each)`);
    const helloRapid = await helloProbeRapid.requestHello();
    const helloRapidMs = Date.now() - t1;
    helloProbeRapid.close();
    assert(helloRapid.fps === 60, 'hello reports 60 fps after rapid toggle');
    assert(helloRapidMs < 100, `rapid toggle hello took ${helloRapidMs}ms (want <100ms)`);
    const converge = waitFor(LOG, 'rapid toggle background convergence to 60Hz', (d) => {
        const refreshes = [...d.matchAll(/virtual display refresh updated:[^\n]*/g)].map((x) => x[0]);
        const captures = [...d.matchAll(/capture frame rate updated:[^\n]*/g)].map((x) => x[0]);
        if (!refreshes.length || !captures.length) return false;
        return refreshes[refreshes.length - 1].includes('@60Hz') &&
               captures[captures.length - 1].includes('@60Hz');
    }, 3000, m);
    const convergeMs = Date.now() - t1;
    assert(convergeMs < 2000, `rapid toggle convergence took ${convergeMs}ms (want <2s)`);
    await sleep(250);
    delta = since(LOG, m);
    const refreshLines = [...delta.matchAll(/virtual display refresh updated:[^\n]*/g)].map((x) => x[0]);
    const captureLines = [...delta.matchAll(/capture frame rate updated:[^\n]*/g)].map((x) => x[0]);
    assert(refreshLines.length > 0 && refreshLines[refreshLines.length - 1].includes('@60Hz'),
           'rapid toggle must settle display on 60Hz: ' + JSON.stringify(refreshLines));
    assert(captureLines.length > 0 && captureLines[captureLines.length - 1].includes('@60Hz'),
           'rapid toggle must settle capture on 60Hz: ' + JSON.stringify(captureLines));
    assert(count(readLog(LOG), 'SecondScreen starting') === starts0, 'rapid toggle must stay in-process');
    assert(displayIds(delta).length === 0, 'rapid toggle must not recreate the display');
    assert(!delta.includes('reconfiguring ('), 'rapid toggle must not log reconfiguring');
    assert(!viewer.closed, 'active viewer must stay connected across rapid toggle');
    assert((await health()) === 'ok 1194x834@2', 'health unchanged after rapid toggle');
    results.steps.push({
        step: 'rapid-toggle-60-30-60-convergence', ms: convergeMs,
        immediateMs: rapidOnMs, immediateOffMs: rapidOffMs, helloMs: helloRapidMs, convergeMs,
        displayRefreshes: refreshLines.length, captureUpdates: captureLines.length,
        starts: count(readLog(LOG), 'SecondScreen starting'), displayId,
    });

    // Active viewer keeps receiving live frames after the rate changes (the sparse
    // idle heartbeat arrives within ~5 s; any real screen change would be faster).
    const frameDeadline = Date.now() + 8000;
    while (viewer.frames <= viewerFrames0 && Date.now() < frameDeadline) await sleep(100);
    assert(!viewer.closed, 'active viewer must still be connected after all toggles');
    assert(viewer.frames > viewerFrames0, 'active viewer must keep receiving frames in-process');
    results.steps.push({
        step: 'inprocess-active-viewer-frames',
        starts: count(readLog(LOG), 'SecondScreen starting'), displayId,
        framesBefore: viewerFrames0, framesAfter: viewer.frames,
    });

    try { viewer.ws.close(); } catch {}
    await sleep(400);
    await stopHost(host);
    host = null;

    // ---- Case B: geometry-expanding fps change must still cleanly re-exec ----
    host = spawnHost({
        log: GEOM_LOG, name: 'GeometryProbe', width: 1366, height: 1024, scale: 2,
    });
    const geomPid = host.pid;
    const geomInitial = waitFor(GEOM_LOG, 'geometry case initial 1176x882@60', (t) =>
        t.includes('virtual display created: id=') && t.includes('1176x882 pt -> 2352x1764 px @60Hz') &&
        t.includes('H.264 encoder ready: 2352x1764 @60Hz') &&
        t.includes('capture started for display') && t.includes('2352x1764 @60Hz') &&
        t.includes('capture running'), 12000);
    let geomStarts = count(readLog(GEOM_LOG), 'SecondScreen starting');
    const geomId0 = displayIds(readLog(GEOM_LOG))[0];
    assert(geomStarts === 1, `geometry case starts at 1, got ${geomStarts}`);
    assert((await health()) === 'ok 1176x882@2', 'geometry case starts at sanitized 1176x882@2');
    results.steps.push({ step: 'geometry-initial-1176x882-60hz', ms: geomInitial.ms, starts: geomStarts, displayId: geomId0 });

    // Low-impact ON expands 1366x1024@2 from 1176x882 to native 1366x1024 -> re-exec.
    m = mark(GEOM_LOG);
    process.kill(geomPid, 'SIGUSR1');
    const geomRestartOn = waitFor(GEOM_LOG, 'geometry-expanding low-impact ON restarts to 1366x1024@30', (d, full) =>
        count(full, 'SecondScreen starting') === geomStarts + 1 &&
        d.includes('reconfiguring (low-impact mode on) → 1366x1024 pt @2x, 30 fps…') &&
        tailAfterLastStart(full).includes('low-impact cap: 30 fps (requested 60) — low-impact mode') &&
        tailAfterLastStart(full).includes('1366x1024 pt -> 2732x2048 px @30Hz') &&
        tailAfterLastStart(full).includes('H.264 encoder ready: 2732x2048 @30Hz') &&
        tailAfterLastStart(full).includes('2732x2048 @30Hz') &&
        tailAfterLastStart(full).includes('capture running'), 12000, m);
    geomStarts = count(readLog(GEOM_LOG), 'SecondScreen starting');
    assert(geomStarts === 2, `geometry-expanding toggle must re-exec (starts=${geomStarts})`);
    assert(!since(GEOM_LOG, m).includes('frame rate updated in-process'), 'geometry change must not use in-process path');
    assert((await health()) === 'ok 1366x1024@2', 'geometry case health at 1366x1024@2');
    const geomId1 = displayIds(readLog(GEOM_LOG)).pop();
    results.steps.push({
        step: 'geometry-expanding-low-impact-on-restart', ms: geomRestartOn.ms, starts: geomStarts,
        displayIdBefore: geomId0, displayIdAfter: geomId1,
    });

    // Low-impact OFF shrinks back to 1176x882@2 -> re-exec again.
    m = mark(GEOM_LOG);
    process.kill(geomPid, 'SIGUSR1');
    const geomRestartOff = waitFor(GEOM_LOG, 'geometry-shrinking low-impact OFF restarts to 1176x882@60', (d, full) =>
        count(full, 'SecondScreen starting') === geomStarts + 1 &&
        d.includes('reconfiguring (low-impact mode off) → 1176x882 pt @2x, 60 fps…') &&
        tailAfterLastStart(full).includes('1176x882 pt -> 2352x1764 px @60Hz') &&
        tailAfterLastStart(full).includes('H.264 encoder ready: 2352x1764 @60Hz') &&
        tailAfterLastStart(full).includes('2352x1764 @60Hz') &&
        tailAfterLastStart(full).includes('capture running'), 12000, m);
    geomStarts = count(readLog(GEOM_LOG), 'SecondScreen starting');
    assert(geomStarts === 3, `geometry-shrinking toggle must re-exec (starts=${geomStarts})`);
    assert(!since(GEOM_LOG, m).includes('frame rate updated in-process'), 'geometry shrink must not use in-process path');
    assert((await health()) === 'ok 1176x882@2', 'geometry case health restored to 1176x882@2');
    results.steps.push({
        step: 'geometry-shrinking-low-impact-off-restart', ms: geomRestartOff.ms, starts: geomStarts,
        displayId: displayIds(readLog(GEOM_LOG)).pop(),
    });

    results.finalHealth = await health();
    results.finalStarts = geomStarts;
    results.pidAlive = (() => { try { process.kill(geomPid, 0); return true; } catch { return false; } })();
    results.ok = results.pidAlive && results.finalHealth === 'ok 1176x882@2' && results.finalStarts === 3;
} catch (e) {
    results.ok = false;
    results.error = String(e && e.stack || e);
} finally {
    await stopHost(host);
    try { fs.unlinkSync(CONDITIONS); } catch {}
}
fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
console.log(JSON.stringify({
    ok: results.ok, error: results.error, pid: results.pid, displayId: results.displayId,
    finalHealth: results.finalHealth, finalStarts: results.finalStarts,
    steps: results.steps.map((s) => ({
        step: s.step, ms: s.ms, immediateMs: s.immediateMs, immediateOffMs: s.immediateOffMs,
        helloMs: s.helloMs, displayCaptureMs: s.displayCaptureMs, convergeMs: s.convergeMs,
        starts: s.starts, displayId: s.displayId,
        framesBefore: s.framesBefore, framesAfter: s.framesAfter,
    })),
}, null, 2));
process.exit(results.ok ? 0 : 1);
