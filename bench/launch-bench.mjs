// Measures startup time of a SecondScreen binary.
// Usage: node bench/launch-bench.mjs <binary> [runs] [--json out.json]
// Uses the test ports 18787/18788 and access code 123456 so it never collides
// with a normal instance on 8787/8788. Requires no other SecondScreen running
// (shared /tmp/secondscreen.log).
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import net from 'node:net';

const binary = process.argv[2];
if (!binary) { console.error('usage: launch-bench.mjs <binary> [runs] [--json out.json]'); process.exit(2); }
const runs = Number(process.argv[3] || 5);
const jsonIdx = process.argv.indexOf('--json');
const jsonOut = jsonIdx >= 0 ? process.argv[jsonIdx + 1] : null;

const HTTP_PORT = 18787;
const WS_PORT = 18788;
const CODE = '123456';
const LOG = '/tmp/secondscreen.log';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const now = () => performance.now();

function healthOnce() {
    return new Promise((resolve) => {
        const req = http.request({ host: '127.0.0.1', port: HTTP_PORT, path: '/healthz', agent: false, timeout: 400 }, (res) => {
            let body = '';
            res.on('data', (d) => { body += d; });
            res.on('end', () => resolve(res.statusCode === 200 && body.includes('ok')));
        });
        req.on('error', () => resolve(false));
        req.on('timeout', () => { req.destroy(); resolve(false); });
        req.end();
    });
}

function get(path) {
    return new Promise((resolve, reject) => {
        const t = now();
        const req = http.get({ host: '127.0.0.1', port: HTTP_PORT, path, agent: false }, (res) => {
            const chunks = [];
            res.on('data', (d) => chunks.push(d));
            res.on('end', () => {
                const body = Buffer.concat(chunks);
                resolve({ ms: now() - t, status: res.statusCode, bytes: body.length, headers: res.headers });
            });
        });
        req.on('error', reject);
    });
}

function tcpProbe(port) {
    return new Promise((resolve) => {
        const socket = net.connect({ host: '127.0.0.1', port });
        let done = false;
        const finish = (ok) => { if (done) return; done = true; socket.destroy(); resolve(ok); };
        socket.setTimeout(150, () => finish(false));
        socket.on('connect', () => finish(true));
        socket.on('error', () => finish(false));
    });
}

function parseClock(text) {
    const m = text.match(/^(\d\d):(\d\d):(\d\d)\.(\d{3})/);
    if (!m) return null;
    return ((+m[1]) * 3600 + (+m[2]) * 60 + (+m[3])) * 1000 + (+m[4]);
}

function logTimeline(content) {
    const times = {};
    let start = null;
    for (const line of content.split('\n')) {
        const t = parseClock(line);
        if (t === null) continue;
        if (start === null) { start = t; times.start = 0; }
        const rel = t - start;
        if (line.includes('H.264 encoder ready')) times.encoderReady = rel;
        if (line.includes('virtual display created')) times.displayCreated = rel;
        if (line.includes('virtual display mode')) times.displayMode = rel;
        if (line.includes('arranged virtual display')) times.arranged = rel;
        if (line.includes('Open one of these')) times.urlsPrinted = rel;
        if (line.includes('capture started for')) times.captureStarted = rel;
        if (line.includes('capture running')) times.captureRunning = rel;
        if (line.includes('first captured frame')) times.firstCapturedFrame = rel;
        if (line.includes('stream config')) times.streamConfig = rel;
    }
    return times;
}

const results = [];
for (let run = 0; run < runs; run++) {
    try { fs.unlinkSync(LOG); } catch {}
    await sleep(350);
    const t0 = now();
    const child = spawn(binary, ['--access-code', CODE, '--http-port', String(HTTP_PORT), '--ws-port', String(WS_PORT)], {
        env: { ...process.env, SECONDSCREEN_NO_UI: '1' },
        stdio: ['ignore', 'ignore', 'ignore'],
    });
    let exited = false;
    child.on('exit', () => { exited = true; });

    const wall = {};
    let stopWatch = false;
    const watcher = (async () => {
        while (!stopWatch) {
            let content = '';
            try { content = fs.readFileSync(LOG, 'utf8'); } catch {}
            if (!wall.logStart && content.includes('SecondScreen starting')) wall.logStart = now() - t0;
            if (!wall.captureStarted && content.includes('capture started for')) wall.captureStarted = now() - t0;
            if (!wall.firstFrame && content.includes('first captured frame')) { wall.firstFrame = now() - t0; break; }
            if (now() - t0 > 6000) break;
            await sleep(2);
        }
    })();
    const polls = (async () => {
        let health = null, wsTcp = null;
        while (now() - t0 < 6000) {
            if (health === null) { if (await healthOnce()) health = now() - t0; }
            if (wsTcp === null) { if (await tcpProbe(WS_PORT)) wsTcp = now() - t0; }
            if (health !== null && wsTcp !== null) break;
            await sleep(1.5);
        }
        return { health, wsTcp };
    })();
    const p = await polls;
    await Promise.race([watcher, sleep(3000)]);
    let page = null;
    if (p.health !== null) {
        try { page = await get(`/?k=${CODE}`); } catch (e) { page = { error: String(e) }; }
    }
    stopWatch = true;
    let log = '';
    try { log = fs.readFileSync(LOG, 'utf8'); } catch {}
    const timeline = logTimeline(log);
    if (!exited) {
        child.kill('SIGTERM');
        const deadline = now() + 1500;
        while (!exited && now() < deadline) await sleep(10);
        if (!exited) child.kill('SIGKILL');
    }
    await sleep(250);
    results.push({
        run,
        wall: { health: p.health, wsTcp: p.wsTcp, captureStarted: wall.captureStarted ?? null, firstFrame: wall.firstFrame ?? null, logStart: wall.logStart ?? null },
        timeline,
        page: page ? { status: page.status, bytes: page.bytes, ms: page.ms } : null,
    });
}

function stats(values) {
    const v = values.filter((x) => typeof x === 'number').sort((a, b) => a - b);
    if (!v.length) return null;
    const mean = v.reduce((a, b) => a + b, 0) / v.length;
    const median = v.length % 2 ? v[(v.length - 1) / 2] : (v[v.length / 2 - 1] + v[v.length / 2]) / 2;
    return { n: v.length, mean: +mean.toFixed(1), median: +median.toFixed(1), min: +v[0].toFixed(1), max: +v[v.length - 1].toFixed(1) };
}

const summary = {
    externalFirstFrameMs: stats(results.map((r) => r.wall.firstFrame)),
    externalCaptureStartedMs: stats(results.map((r) => r.wall.captureStarted)),
    healthReadyMs: stats(results.map((r) => r.wall.health)),
    wsPortReadyMs: stats(results.map((r) => r.wall.wsTcp)),
    pageFetchMs: stats(results.map((r) => r.page?.ms)),
    pageBytes: results[0]?.page?.bytes ?? null,
    log: {
        encoderReady: stats(results.map((r) => r.timeline.encoderReady)),
        displayCreated: stats(results.map((r) => r.timeline.displayCreated)),
        urlsPrinted: stats(results.map((r) => r.timeline.urlsPrinted)),
        captureStarted: stats(results.map((r) => r.timeline.captureStarted)),
        firstCapturedFrame: stats(results.map((r) => r.timeline.firstCapturedFrame)),
    },
    runs: results,
};
console.log(JSON.stringify(summary, null, 2));
if (jsonOut) fs.writeFileSync(jsonOut, JSON.stringify(summary, null, 2));
