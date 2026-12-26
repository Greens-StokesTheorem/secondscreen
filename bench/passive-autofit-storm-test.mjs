// End-to-end test for the passive auto-fit one-shot budget.
//
// Reproduces the passive-page restart storm: two headless Edge pages join in
// passive/prewarm mode (no autostart, no tap) reporting different panels
// (1389x842 @2 -> 1308x792 @2 sanitized, and 1920x1080 @1). Before the fix the
// host re-execs itself forever as the two pages reconnect with mismatched
// geometries; after the fix at most one passive-triggered auto-fit is allowed
// per launch lineage (initial start + one passive refit), then the geometry
// stays stable. Activating a passive page or opening an active client with a
// different panel still refits normally through the active path.
//
// Usage:
//   node bench/passive-autofit-storm-test.mjs [binary] [jsonOut] [logPath] [--baseline]
//
// Launches its own host on ports 19887/19888 with auto-size enabled, uses
// unique virtual-display serial 18, and cleans up host/Edge processes on exit.
// --baseline treats restart churn as the expected outcome (for testing a
// pre-fix binary); the default mode asserts the fixed, quiescent behavior.
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';

const ROOT = new URL('..', import.meta.url).pathname;
const rawArgs = process.argv.slice(2);
const baselineMode = rawArgs.includes('--baseline');
const positional = rawArgs.filter((a) => !a.startsWith('--'));
const binary = positional[0] || `${ROOT}.build/release/SecondScreen`;
const jsonOut = positional[1] || `${ROOT}bench/results/passive-autofit-storm.json`;
const logPath = positional[2] || '/tmp/passive-autofit-storm.log';

const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const HTTP_PORT = 19887;
const WS_PORT = 19888;
const CODE = '123456';
const base = `http://127.0.0.1:${HTTP_PORT}`;
const HOST_NAME = 'PassiveStorm';
const VIRTUAL_SERIAL = '18';
const STORM_WINDOW_MS = 10_000;
const CDP_PORTS = { a: 19671, b: 19672, c: 19673 };
const PROFILES = {
    a: '/tmp/edge-passive-storm-a',
    b: '/tmp/edge-passive-storm-b',
    c: '/tmp/edge-passive-storm-c',
};

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const now = () => performance.now();
const readLog = () => { try { return fs.readFileSync(logPath, 'utf8'); } catch { return ''; } };
const count = (text, needle) => text.split(needle).length - 1;
const startsCount = () => count(readLog(), 'SecondScreen starting');
const tailAfterLastStart = (text) => {
    const i = text.lastIndexOf('SecondScreen starting');
    return i >= 0 ? text.slice(i) : '';
};

async function health() {
    try {
        const r = await fetch(`${base}/healthz`, { cache: 'no-store', signal: AbortSignal.timeout(800) });
        const text = (await r.text()).trim();
        return r.ok ? text : null;
    } catch { return null; }
}
function pidOnPort() {
    try {
        return execSync(`lsof -ti tcp:${HTTP_PORT} -sTCP:LISTEN | head -1`, { encoding: 'utf8' }).trim();
    } catch { return ''; }
}
function listeningPidOn(port) {
    try {
        return execSync(`lsof -ti tcp:${port} -sTCP:LISTEN | head -1`, { encoding: 'utf8' }).trim();
    } catch { return ''; }
}
function pidAlive(pid) {
    try { process.kill(pid, 0); return true; } catch { return false; }
}

async function waitFor(desc, pred, timeoutMs = 12000, intervalMs = 100) {
    const t0 = now();
    let last = null;
    while (now() - t0 < timeoutMs) {
        try { last = await pred(); } catch (e) { last = { error: String(e) }; }
        if (last && last.ok) return { ms: Math.round(now() - t0), value: last };
        await sleep(intervalMs);
    }
    const tail = tailAfterLastStart(readLog()).split('\n').slice(-25).join('\n');
    throw new Error(`timeout waiting for ${desc}; last=${JSON.stringify(last)}\nlog tail:\n${tail}`);
}

class CdpPage {
    constructor(name, cdpPort) {
        this.name = name;
        this.cdpPort = cdpPort;
        this.profile = PROFILES[name];
        this.edge = null;
        this.ws = null;
        this.nextId = 0;
        this.pending = new Map();
        this.pageErrors = [];
    }

    async launch() {
        fs.rmSync(this.profile, { recursive: true, force: true });
        this.edge = spawn(EDGE, [
            '--headless=new', `--remote-debugging-port=${this.cdpPort}`, `--user-data-dir=${this.profile}`,
            '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
            '--window-size=1194,834', '--hide-scrollbars', '--mute-audio',
            '--disable-background-timer-throttling', 'about:blank',
        ], { stdio: ['ignore', 'ignore', 'ignore'] });

        let target = null;
        for (let i = 0; i < 120 && !target; i++) {
            try {
                const list = await (await fetch(`http://127.0.0.1:${this.cdpPort}/json`,
                    { signal: AbortSignal.timeout(800) })).json();
                target = list.find((t) => t.type === 'page');
            } catch {}
            if (!target) await sleep(50);
        }
        if (!target) throw new Error(`no CDP target for page ${this.name} on ${this.cdpPort}`);

        this.ws = new WebSocket(target.webSocketDebuggerUrl);
        await new Promise((res, rej) => { this.ws.onopen = res; this.ws.onerror = rej; });
        this.ws.onmessage = (ev) => {
            const m = JSON.parse(ev.data);
            if (m.id && this.pending.has(m.id)) {
                const p = this.pending.get(m.id);
                this.pending.delete(m.id);
                m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
            } else if (m.method === 'Runtime.exceptionThrown') {
                this.pageErrors.push(`[${this.name}] ` + m.params.exceptionDetails.text + ' ' +
                    (m.params.exceptionDetails.exception?.description || ''));
            } else if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') {
                this.pageErrors.push(`[${this.name}] ` +
                    m.params.args.map((a) => a.value ?? a.description).join(' '));
            }
        };
        await this.send('Runtime.enable');
        await this.send('Page.enable');
    }

    send(method, params = {}) {
        return new Promise((res, rej) => {
            const n = ++this.nextId;
            const timer = setTimeout(() => {
                this.pending.delete(n);
                rej(new Error(`CDP timeout: ${method}`));
            }, 10000);
            this.pending.set(n, {
                res: (v) => { clearTimeout(timer); res(v); },
                rej: (e) => { clearTimeout(timer); rej(e); },
            });
            this.ws.send(JSON.stringify({ id: n, method, params }));
        });
    }

    async navigate(url) {
        await this.send('Page.navigate', { url });
    }

    async evaluate(expression) {
        const r = await this.send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
        return r.result?.value;
    }

    async tapToConnect() {
        // Same DOM click path a user tap triggers: form submit -> start() -> activate.
        await this.evaluate(`document.getElementById('ov-btn').click()`);
    }

    kill() {
        try { this.ws?.close(); } catch {}
        try { this.edge?.kill('SIGKILL'); } catch {}
        try { execSync(`pkill -9 -f 'remote-debugging-port=${this.cdpPort}' || true`); } catch {}
        try { execSync(`pkill -9 -f '${this.profile}' || true`); } catch {}
    }
}

const results = {
    binary, baselineMode, base, logPath, startedAt: new Date().toISOString(),
    params: { width: 1194, height: 834, scale: 2, autoSize: true, stormWindowMs: STORM_WINDOW_MS },
    phases: {},
};
let host = null;
const pages = [];
let cleanup = {};

async function cleanupAll() {
    for (const page of pages) page.kill();
    await sleep(250);
    for (const p of Object.values(PROFILES)) fs.rmSync(p, { recursive: true, force: true });

    if (host) {
        try { host.kill('SIGTERM'); } catch {}
        for (let i = 0; i < 30; i++) {
            if (!pidAlive(host.pid)) break;
            await sleep(100);
        }
        if (pidAlive(host.pid)) {
            try { host.kill('SIGKILL'); } catch {}
        }
        await sleep(250);
        const leftoverPid = listeningPidOn(HTTP_PORT);
        if (leftoverPid) {
            try { process.kill(Number(leftoverPid), 'SIGKILL'); } catch {}
            await sleep(150);
        }
        cleanup = {
            hostAlive: pidAlive(host.pid),
            httpPortBusy: !!listeningPidOn(HTTP_PORT),
            wsPortBusy: !!listeningPidOn(WS_PORT),
        };
    }
    for (const p of Object.values(PROFILES)) fs.rmSync(p, { recursive: true, force: true });
    results.cleanup = cleanup;
}

try {
    if (!fs.existsSync(binary)) throw new Error(`host binary not found: ${binary}`);
    const busyHttp = listeningPidOn(HTTP_PORT);
    const busyWs = listeningPidOn(WS_PORT);
    if (busyHttp || busyWs) {
        throw new Error(`test ports busy: http=${busyHttp || 'free'} ws=${busyWs || 'free'}`);
    }
    for (const [name, port] of Object.entries(CDP_PORTS)) {
        if (listeningPidOn(port)) throw new Error(`CDP port ${port} (${name}) already in use`);
    }
    try { fs.unlinkSync(logPath); } catch {}
    fs.mkdirSync(new URL('./results/', import.meta.url).pathname, { recursive: true });

    // 1) Fresh host: auto-size on with explicit starting geometry (1194x834@2).
    host = spawn(binary, [
        '--width', '1194', '--height', '834', '--scale', '2', '--auto-size',
        '--no-arrange', '--no-cursor',
        '--http-port', String(HTTP_PORT), '--ws-port', String(WS_PORT),
        '--access-code', CODE, '--name', HOST_NAME,
    ], {
        env: {
            ...process.env,
            SECONDSCREEN_NO_UI: '1',
            SECONDSCREEN_LOG: logPath,
            SECONDSCREEN_VIRTUAL_SERIAL: VIRTUAL_SERIAL,
        },
        stdio: ['ignore', 'ignore', 'ignore'],
    });
    const hostPid = host.pid;
    results.hostPid = hostPid;

    await waitFor('initial host health ok 1194x834@2', async () => {
        const h = await health();
        return { ok: h === 'ok 1194x834@2' && startsCount() >= 1, h, starts: startsCount() };
    }, 15000);
    await sleep(400);
    const initialHealth = await health();
    const initialStarts = startsCount();
    const initialPid = pidOnPort();
    results.phases.initial = { health: initialHealth, starts: initialStarts, pid: initialPid };

    // 2) First passive page A: 1389x842 @2 -> sanitized 1308x792 @2. This one
    //    passive refit is allowed on a fresh launch.
    const pageA = new CdpPage('a', CDP_PORTS.a);
    pages.push(pageA);
    await pageA.launch();
    const startsBeforeA = startsCount();
    const tA = now();
    await pageA.navigate(`${base}/?k=${CODE}&gw=1389&gh=842&gdpr=2`);
    await waitFor('passive page A refit to ok 1308x792@2', async () => {
        const h = await health();
        return { ok: h === 'ok 1308x792@2' && startsCount() > startsBeforeA, h, starts: startsCount() };
    }, 12000);
    const firstFitMs = Math.round(now() - tA);
    await waitFor('page A passive reconnect prewarm after refit', () => {
        const tail = tailAfterLastStart(readLog());
        return { ok: tail.includes('client prewarming'), tail: tail.slice(-400) };
    }, 12000);
    results.phases.firstPassiveFit = {
        startsBefore: startsBeforeA,
        startsAfter: startsCount(),
        health: await health(),
        firstFitMs,
        pid: pidOnPort(),
        pageAPrewarmed: true,
    };

    // 3) Second passive page B: 1920x1080 @1. Observe 10 s for restart ping-pong.
    const pageB = new CdpPage('b', CDP_PORTS.b);
    pages.push(pageB);
    await pageB.launch();
    const startsBeforeStorm = startsCount();
    const healthBeforeStorm = await health();
    const prewarmsBeforeB = count(readLog(), 'client prewarming');
    const reconfigsBeforeStorm = count(readLog(), 'reconfiguring (');
    const tStorm = now();
    await pageB.navigate(`${base}/?k=${CODE}&gw=1920&gh=1080&gdpr=1`);

    let lastHealth = healthBeforeStorm;
    let lastStarts = startsBeforeStorm;
    let healthChanges = 0;
    let bPrewarmMs = null;
    const healthTrace = [{ ms: 0, health: lastHealth }];
    const startTrace = [{ ms: 0, starts: lastStarts }];
    for (let elapsed = 0; elapsed < STORM_WINDOW_MS;) {
        await sleep(250);
        elapsed = Math.round(now() - tStorm);
        const h = await health();
        if (h !== lastHealth) {
            healthChanges++;
            healthTrace.push({ ms: elapsed, health: h });
            lastHealth = h;
        }
        const st = startsCount();
        if (st !== lastStarts) {
            startTrace.push({ ms: elapsed, starts: st });
            lastStarts = st;
        }
        if (bPrewarmMs === null && count(readLog(), 'client prewarming') > prewarmsBeforeB) {
            bPrewarmMs = elapsed;
        }
    }
    const stormLog = readLog();
    const startsAfterStorm = startsCount();
    const healthAfterStorm = await health();
    results.phases.storm = {
        windowMs: STORM_WINDOW_MS,
        startsBefore: startsBeforeStorm,
        startsAfter: startsAfterStorm,
        startsDuring: startsAfterStorm - startsBeforeStorm,
        healthBefore: healthBeforeStorm,
        healthAfter: healthAfterStorm,
        healthChanges,
        healthTrace,
        startTrace,
        reconfigsDuring: count(stormLog, 'reconfiguring (') - reconfigsBeforeStorm,
        ignoredPassiveLogLines: count(stormLog, 'passive auto-fit already used this launch'),
        bPrewarmed: bPrewarmMs !== null,
        bPrewarmMs,
        pid: pidOnPort(),
    };

    if (!baselineMode) {
        // 4a) Tapping passive page B must still refit through the active path even
        //     though the passive budget was already spent.
        const startsBeforeTap = startsCount();
        const tTap = now();
        await pageB.tapToConnect();
        await waitFor('tap on page B refits to ok 1920x1080@1', async () => {
            const h = await health();
            return { ok: h === 'ok 1920x1080@1' && startsCount() > startsBeforeTap, h, starts: startsCount() };
        }, 12000);
        await waitFor('page B active after refit', () => {
            const tail = tailAfterLastStart(readLog());
            return { ok: tail.includes('client active'), tail: tail.slice(-400) };
        }, 10000);
        results.phases.activateSecondClient = {
            startsBefore: startsBeforeTap,
            startsAfter: startsCount(),
            startsDelta: startsCount() - startsBeforeTap,
            health: await health(),
            activateMs: Math.round(now() - tTap),
            pid: pidOnPort(),
        };

        // Disconnect B so the next active client is the sole viewer.
        await pageB.navigate('about:blank');
        await waitFor('page B left (0 active)', () => {
            const tail = tailAfterLastStart(readLog());
            return { ok: /client left .* 0 active/.test(tail), tail: tail.slice(-400) };
        }, 8000);

        // 4b) Third client, actively joining with a different panel (1024x768 @2).
        const pageC = new CdpPage('c', CDP_PORTS.c);
        pages.push(pageC);
        await pageC.launch();
        const startsBeforeC = startsCount();
        const tC = now();
        await pageC.navigate(`${base}/?k=${CODE}&autostart=1&gw=1024&gh=768&gdpr=2`);
        await waitFor('third active client refits to ok 1024x768@2', async () => {
            const h = await health();
            return { ok: h === 'ok 1024x768@2' && startsCount() > startsBeforeC, h, starts: startsCount() };
        }, 12000);
        await waitFor('third active client active after refit', () => {
            const tail = tailAfterLastStart(readLog());
            return { ok: tail.includes('client active'), tail: tail.slice(-400) };
        }, 10000);
        results.phases.activeThirdClient = {
            startsBefore: startsBeforeC,
            startsAfter: startsCount(),
            startsDelta: startsCount() - startsBeforeC,
            health: await health(),
            fitMs: Math.round(now() - tC),
            pid: pidOnPort(),
        };

        await sleep(1000);
    }

    const finalLog = readLog();
    results.final = {
        health: await health(),
        starts: startsCount(),
        pid: pidOnPort(),
        ignoredPassiveLogLines: count(finalLog, 'passive auto-fit already used this launch'),
        pageErrors: pages.flatMap((p) => p.pageErrors),
    };
    const pidPreserved = initialPid !== '' && results.final.pid === initialPid;
    results.pidPreservedAcrossRefits = pidPreserved;
    results.pageErrors = results.final.pageErrors;

    if (baselineMode) {
        results.ok = initialHealth === 'ok 1194x834@2' &&
            results.phases.firstPassiveFit.startsAfter === 2 &&
            results.phases.storm.startsDuring > 0 &&
            results.phases.storm.healthChanges > 0;
        results.expectation = 'baseline: passive pages cause repeated starts/health flips';
    } else {
        const p1 = results.phases.firstPassiveFit;
        const st = results.phases.storm;
        const p3 = results.phases.activateSecondClient;
        const p4 = results.phases.activeThirdClient;
        results.ok = initialHealth === 'ok 1194x834@2' &&
            initialStarts === 1 &&
            p1.startsAfter === 2 && p1.health === 'ok 1308x792@2' && p1.pageAPrewarmed &&
            st.startsDuring === 0 && st.startsAfter === 2 &&
            st.healthChanges === 0 && st.healthAfter === 'ok 1308x792@2' &&
            st.bPrewarmed && st.ignoredPassiveLogLines >= 1 &&
            p3.startsDelta === 1 && p3.health === 'ok 1920x1080@1' &&
            p4.startsDelta === 1 && p4.health === 'ok 1024x768@2' &&
            results.final.health === 'ok 1024x768@2' &&
            results.final.starts === 4 &&
            results.final.pageErrors.length === 0 &&
            pidPreserved;
        results.expectation = 'fixed: <=2 starts total, stable health, active refits still work';
    }
} catch (e) {
    results.ok = false;
    results.error = String(e && e.stack || e);
} finally {
    await cleanupAll();
}
try {
    fs.mkdirSync(new URL('./results/', import.meta.url).pathname, { recursive: true });
    fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
} catch (e) {
    console.error('could not write results JSON:', e);
}
console.log(JSON.stringify({
    ok: results.ok, error: results.error, baselineMode,
    phases: Object.fromEntries(Object.entries(results.phases).map(([k, v]) => [k, {
        health: v.health, starts: v.starts, startsAfter: v.startsAfter,
        startsDuring: v.startsDuring, startsDelta: v.startsDelta,
        healthChanges: v.healthChanges, ignoredPassiveLogLines: v.ignoredPassiveLogLines,
        bPrewarmed: v.bPrewarmed, firstFitMs: v.firstFitMs, activateMs: v.activateMs,
    }])),
    final: results.final, cleanup: results.cleanup,
}, null, 2));
process.exit(results.ok ? 0 : 1);
