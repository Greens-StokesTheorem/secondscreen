// CPU benchmark for host + headless Edge client using `ps` sampling.
// Usage:
//   node bench/cpu-bench.mjs static <hostPid> [url] [seconds] [--json out.json]
//   node bench/cpu-bench.mjs idle <hostPid> [seconds] [--json out.json]
// `static` launches Edge headless with autostart=1, waits for playback, then
// samples CPU of the Edge process tree and the SecondScreen process.
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';
const mode = process.argv[2];
const hostPid = Number(process.argv[3]);
let rest = process.argv.slice(4);
const secIdx = rest.findIndex((v) => /^\d+$/.test(v) && Number(v) >= 2);
let seconds = 10;
let url = 'http://127.0.0.1:8787/?k=123456&autostart=1&gw=1194&gh=834&gdpr=2';
if (secIdx >= 0) {
    seconds = Number(rest[secIdx]);
    if (mode === 'static' && secIdx > 0) url = rest[0];
}
const jsonIdx = process.argv.indexOf('--json');
const jsonOut = jsonIdx >= 0 ? process.argv[jsonIdx + 1] : null;
const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function psSnapshot() {
    const out = execSync('ps -axo pid=,ppid=,%cpu=,rss=,comm=', { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    const procs = [];
    for (const line of out.split('\n')) {
        const m = line.trim().match(/^(\d+)\s+(\d+)\s+([\d.]+)\s+(\d+)\s+(.+)$/);
        if (!m) continue;
        procs.push({ pid: +m[1], ppid: +m[2], cpu: +m[3], rss: +m[4] / 1024, comm: m[5] });
    }
    return procs;
}
function descendants(procs, root) {
    const children = new Map();
    for (const p of procs) { if (!children.has(p.ppid)) children.set(p.ppid, []); children.get(p.ppid).push(p); }
    const seen = new Set(), stack = [root], list = [];
    while (stack.length) {
        const pid = stack.pop();
        if (seen.has(pid)) continue;
        seen.add(pid);
        const p = procs.find((x) => x.pid === pid);
        if (p) list.push(p);
        for (const c of children.get(pid) || []) stack.push(c.pid);
    }
    return list;
}
async function sample(hostPid, edgeRoot, seconds) {
    const samples = [];
    const end = performance.now() + seconds * 1000;
    while (performance.now() < end) {
        const procs = psSnapshot();
        const host = procs.find((p) => p.pid === hostPid);
        const edge = edgeRoot ? descendants(procs, edgeRoot) : [];
        // Exclude the `ps` process and anything in our Node tree except Edge root tree.
        const edgeCpu = edge.reduce((a, p) => a + p.cpu, 0);
        samples.push({
            t: +((performance.now() - (end - seconds * 1000)) / 1000).toFixed(2),
            hostCpu: host?.cpu ?? null,
            hostRssMB: host ? +host.rss.toFixed(1) : null,
            edgeCpu: edgeRoot ? +edgeCpu.toFixed(1) : null,
            edgeProcs: edgeRoot ? edge.filter((p) => p.cpu > 0.05).map((p) => ({ pid: p.pid, cpu: p.cpu, rss: +p.rss.toFixed(0), comm: p.comm.split('/').pop().slice(0, 30) })) : undefined,
            edgeRssMB: edgeRoot ? +edge.reduce((a, p) => a + p.rss, 0).toFixed(0) : undefined,
        });
        await sleep(500);
    }
    return samples;
}
function summarize(samples, key) {
    const v = samples.map((s) => s[key]).filter((x) => typeof x === 'number').sort((a, b) => a - b);
    if (!v.length) return null;
    return { mean: +(v.reduce((a, b) => a + b, 0) / v.length).toFixed(2), median: +v[Math.floor(v.length / 2)].toFixed(2), min: +v[0].toFixed(2), max: +v[v.length - 1].toFixed(2) };
}

if (mode === 'idle') {
    await sleep(1500);
    const samples = await sample(hostPid, null, seconds);
    const out = { mode, hostPid, seconds, hostCpu: summarize(samples, 'hostCpu'), hostRssMB: summarize(samples, 'hostRssMB'), samples };
    console.log(JSON.stringify(out, null, 2));
    if (jsonOut) fs.writeFileSync(jsonOut, JSON.stringify(out, null, 2));
    process.exit(0);
}

if (mode !== 'static') { console.error('usage: cpu-bench.mjs static|idle <hostPid> ...'); process.exit(2); }

const profile = '/tmp/edge-cpu-bench-profile';
fs.rmSync(profile, { recursive: true, force: true });
const edge = spawn(EDGE, [
    '--headless=new', '--user-data-dir=' + profile, '--no-first-run', '--no-default-browser-check',
    '--autoplay-policy=no-user-gesture-required', '--window-size=1194,834', '--hide-scrollbars', '--mute-audio',
    '--disable-background-timer-throttling', url,
], { stdio: ['ignore', 'ignore', 'pipe'] });
let stderr = ''; edge.stderr.on('data', (d) => { stderr += d.toString(); });
// Wait until the video has been playing for a couple of seconds (or timeout).
await sleep(5000);
const samples = await sample(hostPid, edge.pid, seconds);
const out = {
    mode, hostPid, edgePid: edge.pid, url, seconds,
    hostCpu: summarize(samples, 'hostCpu'),
    hostRssMB: summarize(samples, 'hostRssMB'),
    edgeTreeCpu: summarize(samples, 'edgeCpu'),
    edgeTreeRssMB: summarize(samples, 'edgeRssMB'),
    samples,
};
console.log(JSON.stringify(out, null, 2));
if (jsonOut) fs.writeFileSync(jsonOut, JSON.stringify(out, null, 2));
edge.kill('SIGTERM');
setTimeout(() => { try { edge.kill('SIGKILL'); } catch {} process.exit(0); }, 500);
