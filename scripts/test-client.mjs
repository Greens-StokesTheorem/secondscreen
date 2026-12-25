// Quick protocol test client for SecondScreen.
// Usage: node scripts/test-client.mjs [host] [wsPort] [code] [seconds] [out.mp4]
import fs from 'node:fs';

const host = process.argv[2] || '127.0.0.1';
const port = Number(process.argv[3] || 8788);
const code = process.argv[4] || '123456';
const seconds = Number(process.argv[5] || 5);
const outPath = process.argv[6] || '/tmp/secondscreen-capture.mp4';

const ws = new WebSocket(`ws://${host}:${port}/`);
ws.binaryType = 'arraybuffer';

let codec = null;
let init = null;
let frames = [];
let keyframes = 0;
let nonKey = 0;
let totalBytes = 0;
let startedAt = 0;

function stop() {
  try { ws.close(); } catch {}
  finish();
}
let finished = false;
function finish() {
  if (finished) return;
  finished = true;
  if (init) {
    fs.writeFileSync(outPath, Buffer.concat([init, ...frames]));
    console.log(`wrote ${outPath} (${init.length} init + ${frames.reduce((a, b) => a + b.length, 0)} media bytes)`);
  }
  console.log(JSON.stringify({ codec, frames: nonKey, keyframes, totalBytes }));
  process.exit(codec ? 0 : 1);
}

ws.onopen = () => {
  startedAt = Date.now();
  ws.send(JSON.stringify({ type: 'join', code, width: 2388, height: 1668, dpr: 1, ua: 'node-test' }));
  setTimeout(stop, seconds * 1000);
};
ws.onmessage = (ev) => {
  if (typeof ev.data === 'string') {
    console.log('text:', ev.data);
    return;
  }
  const buf = Buffer.from(ev.data);
  totalBytes += buf.length;
  const type = buf[0];
  if (type === 2) {
    const len = buf[1];
    codec = buf.subarray(2, 2 + len).toString('utf8');
    init = buf.subarray(2 + len);
    console.log(`init: codec=${codec}, bytes=${init.length}`);
  } else if (type === 3) {
    const key = buf[1] === 1;
    if (key) keyframes++; else nonKey++;
    frames.push(buf.subarray(2));
  } else {
    console.log('unknown packet type', type, buf.length);
  }
};
ws.onclose = (ev) => {
  console.log('closed', ev.code, ev.reason);
  finish();
};
ws.onerror = (ev) => {
  console.log('ws error', ev.message || ev);
};
