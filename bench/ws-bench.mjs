// Measures WebSocket join → init/first keyframe latency against a running host.
// Usage: node bench/ws-bench.mjs [host] [wsPort] [code] [iterations] [--json out.json]
const host = process.argv[2] || '127.0.0.1';
const wsPort = Number(process.argv[3] || 18788);
const code = process.argv[4] || '123456';
const iterations = Number(process.argv[5] || 6);
const jsonIdx = process.argv.indexOf('--json');
const jsonOut = jsonIdx >= 0 ? process.argv[jsonIdx + 1] : null;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function one() {
    return new Promise((resolve, reject) => {
        const rec = { openMs: null, helloMs: null, initMs: null, firstFrameMs: null, firstKeyMs: null, firstBytes: null, framesBeforeKey: 0 };
        const t0 = performance.now();
        let ws, joinSentAt = 0;
        const timer = setTimeout(() => { try { ws?.close(); } catch {} ; reject(new Error('timeout: ' + JSON.stringify(rec))); }, 3000);
        try { ws = new WebSocket(`ws://${host}:${wsPort}/`); } catch (e) { clearTimeout(timer); reject(e); return; }
        ws.binaryType = 'arraybuffer';
        ws.onopen = () => {
            rec.openMs = performance.now() - t0;
            joinSentAt = performance.now();
            ws.send(JSON.stringify({ type: 'join', code, width: 1194, height: 834, dpr: 2, ua: 'ws-bench' }));
        };
        ws.onmessage = (ev) => {
            const at = performance.now();
            const rel = () => +(at - joinSentAt).toFixed(2);
            if (typeof ev.data === 'string') {
                try {
                    const msg = JSON.parse(ev.data);
                    if (msg.type === 'hello' && rec.helloMs === null) rec.helloMs = rel();
                    if (msg.type === 'error') { clearTimeout(timer); ws.close(); reject(new Error('server error: ' + msg.message)); }
                } catch {}
                return;
            }
            const bytes = new Uint8Array(ev.data);
            if (rec.firstBytes === null) { rec.firstBytes = rel(); rec.firstBytesType = bytes[0]; }
            if (bytes[0] === 2) {
                if (rec.initMs === null) { rec.initMs = rel(); rec.initBytes = bytes.length; }
                return;
            }
            if (bytes[0] === 3) {
                if (rec.firstFrameMs === null) rec.firstFrameMs = rel();
                if (bytes[1] === 1) {
                    if (rec.firstKeyMs === null) {
                        rec.firstKeyMs = rel();
                        rec.keyFrameBytes = bytes.length;
                        clearTimeout(timer);
                        ws.close();
                        resolve(rec);
                    }
                } else rec.framesBeforeKey++;
            }
        };
        ws.onerror = (e) => { clearTimeout(timer); reject(new Error('ws error ' + (e.message || ''))); };
        ws.onclose = () => { /* resolved on key */ };
    });
}

const results = [];
for (let i = 0; i < iterations; i++) {
    await sleep(350); // let the pipeline return to idle between joins
    try { results.push(await one()); } catch (e) { results.push({ error: String(e) }); }
}
function stats(key) {
    const v = results.map((r) => r[key]).filter((x) => typeof x === 'number').sort((a, b) => a - b);
    if (!v.length) return null;
    const mean = v.reduce((a, b) => a + b, 0) / v.length;
    const median = v.length % 2 ? v[(v.length - 1) / 2] : (v[v.length / 2 - 1] + v[v.length / 2]) / 2;
    return { mean: +mean.toFixed(2), median: +median.toFixed(2), min: +v[0].toFixed(2), max: +v[v.length - 1].toFixed(2) };
}
const summary = {
    host, wsPort, iterations,
    openMs: stats('openMs'), helloMs: stats('helloMs'), initMs: stats('initMs'),
    firstFrameMs: stats('firstFrameMs'), firstKeyMs: stats('firstKeyMs'),
    firstPayloadMs: stats('firstBytes'),
    runs: results,
};
console.log(JSON.stringify(summary, null, 2));
if (jsonOut) (await import('node:fs')).writeFileSync(jsonOut, JSON.stringify(summary, null, 2));
