// Measures the idle CPU floor of headless Edge itself (about:blank) using the same
// process-tree sampling as bench/cpu-bench.mjs, so client stream cost can be
// separated from browser baseline overhead.
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';

const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const profile = '/tmp/edge-floor-profile';
fs.rmSync(profile, { recursive: true, force: true });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const edge = spawn(EDGE, [
    '--headless=new', `--user-data-dir=${profile}`, '--no-first-run', '--no-default-browser-check',
    '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', 'about:blank',
], { stdio: ['ignore', 'ignore', 'ignore'] });

function psSnapshot() {
    const out = execSync('ps -axo pid=,ppid=,%cpu=,rss=,comm=', { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    const procs = [];
    for (const line of out.split('\n')) {
        const m = line.trim().match(/^(\d+)\s+(\d+)\s+([\d.]+)\s+(\d+)\s+(.+)$/);
        if (m) procs.push({ pid: +m[1], ppid: +m[2], cpu: +m[3], rss: +m[4] / 1024 });
    }
    return procs;
}
function tree(all, root) {
    const children = new Map();
    for (const p of all) { if (!children.has(p.ppid)) children.set(p.ppid, []); children.get(p.ppid).push(p); }
    const seen = new Set(), stack = [root], list = [];
    while (stack.length) {
        const pid = stack.pop();
        if (seen.has(pid)) continue;
        seen.add(pid);
        const p = all.find((x) => x.pid === pid);
        if (p) list.push(p);
        for (const c of children.get(pid) || []) stack.push(c.pid);
    }
    return list;
}

await sleep(3500);
const samples = [];
for (let i = 0; i < 18; i++) {
    const t = tree(psSnapshot(), edge.pid);
    samples.push(+t.reduce((a, p) => a + p.cpu, 0).toFixed(1));
    await sleep(500);
}
const sorted = [...samples].sort((a, b) => a - b);
const summary = {
    note: 'headless Edge on about:blank — browser baseline floor, not stream cost',
    samples,
    mean: +(samples.reduce((a, b) => a + b, 0) / samples.length).toFixed(2),
    median: sorted[Math.floor(sorted.length / 2)],
    min: sorted[0], max: sorted[sorted.length - 1],
};
console.log(JSON.stringify(summary, null, 2));
fs.writeFileSync(new URL('./results/v2-edge-floor.json', import.meta.url), JSON.stringify(summary, null, 2));
edge.kill('SIGKILL');
process.exit(0);
