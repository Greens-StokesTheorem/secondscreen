// One controlled live session validating runtime low-impact toggle, automatic
// Low Power / thermal condition handling, and a real HEVC -> H.264 fallback.
// Requires no other SecondScreen running; creates ONE test virtual display on
// alternate ports/identity and cleans it up before exiting.
// Usage: node bench/runtime-toggle-test.mjs [binary] [jsonOut]
import { spawn, spawnSync, execSync } from 'node:child_process';
import fs from 'node:fs';

const ROOT = new URL('..', import.meta.url).pathname;
const binary = process.argv[2] || `${ROOT}.build/release/SecondScreen`;
const jsonOut = process.argv[3] || `${ROOT}bench/results/v1.3.1-runtime-live.json`;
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
const sleepms = (ms) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms);
function waitFor(desc, pred, timeout = 10000) {
    const t0 = Date.now();
    while (Date.now() - t0 < timeout) {
        const text = readLog();
        if (pred(text)) return { ms: Date.now() - t0, text };
        sleepms(45);
    }
    throw new Error(`timeout waiting for ${desc}; lastLog=${tailAfterLastStart(readLog()).slice(-1200)}`);
}
async function health() {
    try { return (await (await fetch(`http://127.0.0.1:${PORT}/healthz`, { signal: AbortSignal.timeout(800) })).text()).trim(); }
    catch { return null; }
}
function assert(cond, msg) { if (!cond) throw new Error('assert failed: ' + msg); }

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
    const starts0 = count(initial.text, 'SecondScreen starting');
    results.steps.push({ step: 'initial-hevc-60hz-0.5-stream', ms: initial.ms, starts: starts0,
        tail: tailAfterLastStart(initial.text).split('\n').filter((l) => /HEVC encoder ready|virtual display created|capture started|Stream scaled|low-impact/.test(l)).slice(0, 8) });

    // 1) Runtime manual low-impact ON via SIGUSR1 (same handler as menu-bar toggle).
    process.kill(pid, 'SIGUSR1');
    let w = waitFor('manual low-impact on -> 30Hz', (t) => {
        if (count(t, 'SecondScreen starting') <= starts0) return false;
        const tail = tailAfterLastStart(t);
        return tail.includes('low-impact cap: 30 fps (requested 60) — low-impact mode') &&
               tail.includes('HEVC encoder ready: 1194x834 @30Hz, target 4 Mb/s, hardware, real-time') &&
               tail.includes('2388x1668 px @30Hz') && tail.includes('capture running') &&
               tail.includes('1194x834 @30Hz');
    });
    let starts = count(w.text, 'SecondScreen starting');
    results.steps.push({ step: 'runtime-low-impact-on', ms: w.ms, starts,
        tail: tailAfterLastStart(w.text).split('\n').filter((l) => /starting|low-impact|encoder ready|virtual display created|capture started/.test(l)).slice(0, 8) });

    // 2) Runtime manual low-impact OFF -> back to 60 fps HEVC.
    process.kill(pid, 'SIGUSR1');
    w = waitFor('manual low-impact off -> 60Hz', (t) => {
        if (count(t, 'SecondScreen starting') <= starts) return false;
        const tail = tailAfterLastStart(t);
        return !tail.includes('low-impact cap:') &&
               tail.includes('HEVC encoder ready: 1194x834 @60Hz, target 4 Mb/s, hardware, real-time') &&
               tail.includes('2388x1668 px @60Hz') && tail.includes('capture running') &&
               tail.includes('1194x834 @60Hz');
    });
    starts = count(w.text, 'SecondScreen starting');
    results.steps.push({ step: 'runtime-low-impact-off', ms: w.ms, starts,
        tail: tailAfterLastStart(w.text).split('\n').filter((l) => /starting|low-impact|encoder ready|virtual display created|capture started/.test(l)).slice(0, 8) });

    // 3) Automatic Low Power Mode -> 30 fps HEVC; then thermal pressure while already
    //    capped at 30 only updates the reason without a display rebuild.
    fs.writeFileSync(CONDITIONS, 'lowPower\n');
    process.kill(pid, 'SIGUSR2');
    w = waitFor('Low Power auto cap -> 30Hz', (t) => {
        if (count(t, 'SecondScreen starting') <= starts) return false;
        const tail = tailAfterLastStart(t);
        return tail.includes('low-impact cap: 30 fps (requested 60) — Low Power Mode') &&
               tail.includes('HEVC encoder ready: 1194x834 @30Hz') && tail.includes('2388x1668 px @30Hz') &&
               tail.includes('capture running');
    });
    starts = count(w.text, 'SecondScreen starting');
    results.steps.push({ step: 'auto-low-power-on', ms: w.ms, starts,
        tail: tailAfterLastStart(w.text).split('\n').filter((l) => /starting|low-impact|encoder ready|virtual display created|capture started/.test(l)).slice(0, 8) });

    fs.writeFileSync(CONDITIONS, 'thermalHot\n');
    process.kill(pid, 'SIGUSR2');
    w = waitFor('thermal reason update without restart', (t) =>
        t.includes('adaptive conditions: 30 fps (thermal pressure)'));
    await sleep(350);
    const afterThermal = readLog();
    assert(count(afterThermal, 'SecondScreen starting') === starts, 'thermal while already capped must not restart');
    results.steps.push({ step: 'auto-thermal-while-capped-no-restart', ms: w.ms, starts,
        logLine: w.text.split('\n').find((l) => l.includes('adaptive conditions: 30 fps (thermal pressure)')) });

    // 4) Back to nominal -> 60 fps HEVC again.
    fs.writeFileSync(CONDITIONS, 'nominal\n');
    process.kill(pid, 'SIGUSR2');
    w = waitFor('conditions nominal -> 60Hz', (t) => {
        if (count(t, 'SecondScreen starting') <= starts) return false;
        const tail = tailAfterLastStart(t);
        return !tail.includes('low-impact cap:') && tail.includes('HEVC encoder ready: 1194x834 @60Hz') &&
               tail.includes('2388x1668 px @60Hz') && tail.includes('capture running');
    });
    starts = count(w.text, 'SecondScreen starting');
    results.steps.push({ step: 'auto-nominal-restored', ms: w.ms, starts,
        tail: tailAfterLastStart(w.text).split('\n').filter((l) => /starting|low-impact|encoder ready|virtual display created|capture started/.test(l)).slice(0, 8) });

    // 5) Real HEVC -> H.264 fallback: headless Edge page with ?nohevc=1 rejects the
    //    HEVC init, sends {"type":"fallback"}, host re-execs with H.264, page reconnects
    //    and plays H.264.
    const smoke = spawnSync('node', [`${ROOT}scripts/browser-smoke.mjs`,
        `http://127.0.0.1:${PORT}/?k=${CODE}&autostart=1&gw=1194&gh=834&gdpr=2&nohevc=1`],
        { encoding: 'utf8', timeout: 26000 });
    const smokeOut = (smoke.stdout || '') + (smoke.stderr || '');
    const infoLine = smokeOut.split('\n').find((l) => l.startsWith('INFO ')) || '';
    let info = null;
    try { info = JSON.parse(infoLine.slice(5)); } catch {}
    const fb = waitFor('fallback re-exec to H.264', (t) => {
        if (count(t, 'SecondScreen starting') <= starts) return false;
        const tail = tailAfterLastStart(t);
        return t.includes('cannot decode HEVC; falling back to H.264') &&
               t.includes('switching to H.264 after browser codec rejection') &&
               tail.includes('H.264 encoder ready: 1194x834 @60Hz, target 4 Mb/s, hardware, real-time') &&
               tail.includes('capture running') && tail.includes('client active');
    }, 12000);
    // Wait until the reconnected H.264 client has reported real playback stats.
    let statsW = { ms: null };
    try {
        statsW = waitFor('H.264 playback stats after fallback', (t) => {
            const tail = tailAfterLastStart(t);
            return /browser stats .*: [1-9][\d.]* fps, [\d.]+ Mb\/s/.test(tail);
        }, 9000);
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
    finalHealth: results.finalHealth, finalStarts: results.finalStarts, steps: results.steps.map((s) => ({ step: s.step, ms: s.ms, starts: s.starts })) }, null, 2));
process.exit(results.ok ? 0 : 1);
