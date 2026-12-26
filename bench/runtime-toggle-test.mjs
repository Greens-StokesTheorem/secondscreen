// One controlled live session validating runtime low-impact toggle, automatic
// Low Power / thermal condition handling (in-process at same geometry), and a real
// HEVC -> H.264 fallback (still re-execs to change codec).
// Requires no other SecondScreen running; creates ONE test virtual display on
// alternate ports/identity and cleans it up before exiting.
// Usage: node bench/runtime-toggle-test.mjs [binary] [jsonOut]
import { spawn, spawnSync, execSync } from 'node:child_process';
import fs from 'node:fs';

const ROOT = new URL('..', import.meta.url).pathname;
const binary = process.argv[2] || `${ROOT}.build/release/SecondScreen`;
const jsonOut = process.argv[3] || `${ROOT}bench/results/10wh-inprocess-fps-runtime.json`;
const LOG = '/tmp/runtime-live.log';
const CONDITIONS = '/tmp/runtime-live-conditions';
const PORT = 18787, WS_PORT = 18788, CODE = '123456';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const readLog = () => { try { return fs.readFileSync(LOG, 'utf8'); } catch { return ''; } };
const count = (text, needle) => text.split(needle).length - 1;
const tailAfterLastStart = (text) => {
    const i = text.lastIndexOf('SecondScreen starting');
    return i >= 0 ? text.slice(i) : '';
};
const displayIds = (text) => [...text.matchAll(/virtual display created: id=(\d+)/g)].map((m) => m[1]);
const sleepms = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
function waitFor(desc, pred, timeout = 10000, from = 0) {
    const t0 = Date.now();
    while (Date.now() - t0 < timeout) {
        const text = readLog();
        const delta = text.slice(from);
        if (pred(delta, text)) return { ms: Date.now() - t0, delta, text };
        sleepms(5);
    }
    throw new Error(`timeout waiting for ${desc}; lastLog=${tailAfterLastStart(readLog()).slice(-1200)}`);
}
async function health() {
    try { return (await (await fetch(`http://127.0.0.1:${PORT}/healthz`, { signal: AbortSignal.timeout(800) })).text()).trim(); }
    catch { return null; }
}
function assert(cond, msg) { if (!cond) throw new Error('assert failed: ' + msg); }
const mark = () => readLog().length;
const briefLines = (text) => text.split('\n')
    .filter((l) => /low-impact|adaptive|frame rate|encoder|capture|virtual display|stream server|warm anchor/.test(l))
    .slice(0, 12);

const results = { binary, startedAt: new Date().toISOString(), steps: [] };
let host = null;
try {
    if (execSync("pgrep -x SecondScreen || true", { encoding: 'utf8' }).trim()) {
        throw new Error('another SecondScreen instance is running; refusing to run live test');
    }
    try { fs.unlinkSync(LOG); } catch {}
    fs.writeFileSync(CONDITIONS, 'nominal\n');
    host = spawn(binary, [
        '--access-code', CODE, '--http-port', String(PORT), '--ws-port', String(WS_PORT), '--name', 'RuntimeProbe',
        '--no-arrange', '--no-auto-size', '--width', '1194', '--height', '834', '--scale', '2',
        '--codec', 'auto', '--stream-scale', '0.5',
    ], {
        env: {
            ...process.env,
            SECONDSCREEN_NO_UI: '1',
            SECONDSCREEN_LOG: LOG,
            SECONDSCREEN_VIRTUAL_SERIAL: '17',
            SECONDSCREEN_TEST_HOOKS: '1',
            SECONDSCREEN_TEST_CONDITIONS_FILE: CONDITIONS,
        },
        stdio: ['ignore', 'ignore', 'ignore'],
    });
    const pid = host.pid;
    results.pid = pid;

    // Initial state: HEVC auto, nominal conditions -> 60 Hz display / 60 fps HEVC,
    // full 2x display with 0.5x (1194x834) stream and 4 Mb/s target.
    const initial = waitFor('initial HEVC 60Hz startup', (t) => {
        const tail = tailAfterLastStart(t);
        return tail.includes('HEVC encoder ready: 1194x834 @60Hz, target 4 Mb/s, hardware, real-time') &&
               tail.includes('virtual display created:') && tail.includes('2388x1668 px @60Hz') &&
               tail.includes('capture started for display') && tail.includes('1194x834 @60Hz') &&
               tail.includes('capture running');
    }, 12000);
    results.health = await health();
    let starts = count(initial.text, 'SecondScreen starting');
    const displayId = displayIds(initial.text)[0];
    assert(starts === 1 && displayId, 'initial single start + display id');
    results.steps.push({ step: 'initial-hevc-60hz-0.5-stream', ms: initial.ms, starts, displayId,
        tail: briefLines(tailAfterLastStart(initial.text)) });

    // 1) Runtime manual low-impact ON via SIGUSR1 (same handler as menu-bar toggle).
    //    Same geometry 1194x834@2 -> applied in-process, no re-exec, same display ID.
    //    Immediate main-path logs vs async capture/display completion are timed apart.
    var m = mark();
    var t0 = Date.now();
    process.kill(pid, 'SIGUSR1');
    var imm = waitFor('manual low-impact on immediate -> 30 fps', (d) =>
        d.includes('low-impact mode on — effective 30 fps') &&
        d.includes('frame rate updated in-process: 60 → 30 fps') &&
        d.includes('low-impact cap: 30 fps (requested 60) — low-impact mode') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @30Hz (was 60Hz)') &&
        d.includes('pipeline frame rate → 30 fps') &&
        d.includes('stream server frame rate → 30 fps'), 2000, m);
    var immediateMs = Date.now() - t0;
    var w = waitFor('manual low-impact on display+capture async @30Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('2388x1668 px @30Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @30Hz`), 2500, m);
    const displayCaptureMs = Date.now() - t0;
    await sleep(150);
    let after = readLog();
    assert(count(after, 'SecondScreen starting') === starts, 'manual low-impact ON must stay in-process');
    assert(displayIds(after.slice(m)).length === 0, 'manual low-impact ON must not recreate display');
    assert(!after.slice(m).includes('reconfiguring ('), 'manual low-impact ON must not log reconfiguring');
    assert((await health()) === 'ok 1194x834@2', 'health unchanged after low-impact ON');
    results.steps.push({ step: 'runtime-low-impact-on', ms: displayCaptureMs, immediateMs,
        displayCaptureMs, starts, displayId, tail: briefLines(w.delta) });

    // 2) Runtime manual low-impact OFF -> back to 60 fps HEVC in-process.
    m = mark();
    t0 = Date.now();
    process.kill(pid, 'SIGUSR1');
    imm = waitFor('manual low-impact off immediate -> 60 fps', (d) =>
        d.includes('low-impact mode off — effective 60 fps') &&
        d.includes('frame rate updated in-process: 30 → 60 fps') &&
        d.includes('frame rate cap cleared — restoring 60 fps') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @60Hz (was 30Hz)') &&
        d.includes('pipeline frame rate → 60 fps') &&
        d.includes('stream server frame rate → 60 fps'), 2000, m);
    immediateMs = Date.now() - t0;
    w = waitFor('manual low-impact off display+capture async @60Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('2388x1668 px @60Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @60Hz`), 2500, m);
    const displayCaptureMs2 = Date.now() - t0;
    await sleep(150);
    after = readLog();
    assert(count(after, 'SecondScreen starting') === starts, 'manual low-impact OFF must stay in-process');
    assert(displayIds(after.slice(m)).length === 0, 'manual low-impact OFF must not recreate display');
    assert(!after.slice(m).includes('reconfiguring ('), 'manual low-impact OFF must not log reconfiguring');
    assert((await health()) === 'ok 1194x834@2', 'health unchanged after low-impact OFF');
    results.steps.push({ step: 'runtime-low-impact-off', ms: displayCaptureMs2, immediateMs,
        displayCaptureMs: displayCaptureMs2, starts, displayId, tail: briefLines(w.delta) });

    // 3) Automatic Low Power Mode -> 30 fps HEVC in-process; then thermal pressure
    //    while already capped at 30 only updates the reason without a rate change.
    fs.writeFileSync(CONDITIONS, 'lowPower\n');
    m = mark();
    t0 = Date.now();
    process.kill(pid, 'SIGUSR2');
    imm = waitFor('Low Power auto cap immediate -> 30 fps', (d) =>
        d.includes('adaptive frame rate → 30 fps (Low Power Mode)') &&
        d.includes('frame rate updated in-process: 60 → 30 fps') &&
        d.includes('low-impact cap: 30 fps (requested 60) — Low Power Mode') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @30Hz (was 60Hz)') &&
        d.includes('pipeline frame rate → 30 fps') &&
        d.includes('stream server frame rate → 30 fps'), 2000, m);
    immediateMs = Date.now() - t0;
    w = waitFor('Low Power auto cap display+capture async @30Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('2388x1668 px @30Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @30Hz`), 2500, m);
    const displayCaptureMs3 = Date.now() - t0;
    await sleep(150);
    after = readLog();
    assert(count(after, 'SecondScreen starting') === starts, 'Low Power auto cap must stay in-process');
    assert(displayIds(after.slice(m)).length === 0, 'Low Power auto cap must not recreate display');
    results.steps.push({ step: 'auto-low-power-on', ms: displayCaptureMs3, immediateMs,
        displayCaptureMs: displayCaptureMs3, starts, displayId, tail: briefLines(w.delta) });

    fs.writeFileSync(CONDITIONS, 'thermalHot\n');
    m = mark();
    process.kill(pid, 'SIGUSR2');
    w = waitFor('thermal reason update without rate change', (d) =>
        d.includes('adaptive conditions: 30 fps (thermal pressure)'), 3000, m);
    await sleep(350);
    const thermalDelta = readLog().slice(m);
    assert(count(readLog(), 'SecondScreen starting') === starts, 'thermal while already capped must not restart');
    assert(!thermalDelta.includes('frame rate updated in-process'), 'thermal reason switch must not update rate');
    results.steps.push({ step: 'auto-thermal-while-capped-no-restart', ms: w.ms, starts,
        logLine: w.delta.split('\n').find((l) => l.includes('adaptive conditions: 30 fps (thermal pressure)')) });

    // 4) Back to nominal -> 60 fps HEVC again in-process.
    fs.writeFileSync(CONDITIONS, 'nominal\n');
    m = mark();
    t0 = Date.now();
    process.kill(pid, 'SIGUSR2');
    imm = waitFor('conditions nominal immediate -> 60 fps', (d) =>
        d.includes('adaptive frame rate → 60 fps') &&
        d.includes('frame rate updated in-process: 30 → 60 fps') &&
        d.includes('frame rate cap cleared — restoring 60 fps') &&
        d.includes('HEVC encoder frame rate updated: 1194x834 @60Hz (was 30Hz)') &&
        d.includes('pipeline frame rate → 60 fps') &&
        d.includes('stream server frame rate → 60 fps'), 2000, m);
    immediateMs = Date.now() - t0;
    w = waitFor('conditions nominal display+capture async @60Hz', (d) =>
        d.includes(`virtual display refresh updated: id=${displayId}`) &&
        d.includes('2388x1668 px @60Hz') &&
        d.includes(`capture frame rate updated: display ${displayId} at 1194x834 @60Hz`), 2500, m);
    const displayCaptureMs4 = Date.now() - t0;
    await sleep(150);
    after = readLog();
    assert(count(after, 'SecondScreen starting') === starts, 'nominal restore must stay in-process');
    assert(displayIds(after.slice(m)).length === 0, 'nominal restore must not recreate display');
    assert((await health()) === 'ok 1194x834@2', 'health unchanged after nominal restore');
    results.steps.push({ step: 'auto-nominal-restored', ms: displayCaptureMs4, immediateMs,
        displayCaptureMs: displayCaptureMs4, starts, displayId, tail: briefLines(w.delta) });

    // 5) Real HEVC -> H.264 fallback: headless Edge page with ?nohevc=1 rejects the
    //    HEVC init, sends {"type":"fallback"}, host re-execs with H.264 (codec change
    //    still requires the full restart path), page reconnects and plays H.264.
    m = mark();
    const smoke = spawnSync('node', [`${ROOT}scripts/browser-smoke.mjs`,
        `http://127.0.0.1:${PORT}/?k=${CODE}&autostart=1&gw=1194&gh=834&gdpr=2&nohevc=1`],
        { encoding: 'utf8', timeout: 26000 });
    const smokeOut = (smoke.stdout || '') + (smoke.stderr || '');
    const infoLine = smokeOut.split('\n').find((l) => l.startsWith('INFO ')) || '';
    let info = null;
    try { info = JSON.parse(infoLine.slice(5)); } catch {}
    const fb = waitFor('fallback re-exec to H.264', (d, t) => {
        if (count(t, 'SecondScreen starting') <= starts) return false;
        const tail = tailAfterLastStart(t);
        return d.includes('cannot decode HEVC; falling back to H.264') &&
               d.includes('switching to H.264 after browser codec rejection') &&
               tail.includes('H.264 encoder ready: 1194x834 @60Hz, target 4 Mb/s, hardware, real-time') &&
               tail.includes('capture running') && tail.includes('client active');
    }, 12000, m);
    // Wait until the reconnected H.264 client has reported real playback stats.
    let statsW = { ms: null };
    try {
        statsW = waitFor('H.264 playback stats after fallback', (d, t) => {
            const tail = tailAfterLastStart(t);
            return /browser stats .*: [1-9][\d.]* fps, [\d.]+ Mb\/s/.test(tail);
        }, 9000, m);
    } catch (e) {
        statsW = { ms: null, error: String(e) };
    }
    await sleep(400);
    const finalLog = readLog();
    results.steps.push({ step: 'live-hevc-to-h264-fallback', smokeExit: smoke.status, smokeMs: smoke.signal ? 'timeout' : undefined,
        info, consoleLines: smokeOut.split('\n').filter((l) => l.includes('[console]') || l.includes('[page error]') || l.startsWith('INFO ')).slice(0, 8),
        statsWaitMs: statsW.ms ?? null, statsWaitError: statsW.error ?? null,
        fallbackLogLines: finalLog.split('\n').filter((l) => /falling back to H.264|switching to H.264|reconfiguring \(codec fallback|H\.264 encoder ready|client active|browser stats|codec not supported/.test(l)).slice(-14),
        starts: count(finalLog, 'SecondScreen starting'), statsWaitedMs: statsW.ms ?? null });
    assert(smoke.status === 0, `browser smoke failed: ${smokeOut.slice(-800)}`);
    assert(info && info.videoWidth === 1194 && info.videoHeight === 834 && info.overlayHidden === true && !info.error,
           'fallback browser did not play 1194x834 H.264 cleanly: ' + infoLine);
    assert(!smokeOut.includes('[page error]'), 'page errors during fallback');
    assert(/\[console\] init: codec=avc1\./.test(smokeOut), 'expected H.264 init after fallback in smoke console');
    results.finalHealth = await health();
    results.pidAlive = (() => { try { process.kill(pid, 0); return true; } catch { return false; } })();
    results.finalStarts = count(finalLog, 'SecondScreen starting');
    results.ok = results.pidAlive && results.finalHealth === 'ok 1194x834@2' && results.finalStarts === starts + 1;
} catch (e) {
    results.ok = false;
    results.error = String(e && e.stack || e);
} finally {
    if (host) {
        try { host.kill('SIGTERM'); } catch {}
        await sleep(700);
        try { host.kill('SIGKILL'); } catch {}
    }
    try { fs.unlinkSync(CONDITIONS); } catch {}
    try { execSync("pkill -9 -f 'remote-debugging-port=19500' || true"); } catch {}
}
fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
console.log(JSON.stringify({ ok: results.ok, error: results.error, pid: results.pid, pidAlive: results.pidAlive,
    finalHealth: results.finalHealth, finalStarts: results.finalStarts,
    steps: results.steps.map((s) => ({ step: s.step, ms: s.ms, immediateMs: s.immediateMs,
        displayCaptureMs: s.displayCaptureMs, starts: s.starts })) }, null, 2));
process.exit(results.ok ? 0 : 1);
