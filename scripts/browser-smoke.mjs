// Headless browser smoke test for the viewer page using Edge + raw CDP.
import { spawn } from 'node:child_process';
import fs from 'node:fs';

const edge = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const url = process.argv[2] || 'http://127.0.0.1:8787/?k=123456&autostart=1&gw=1194&gh=834&gdpr=2';
const port = 9333;
const profile = '/tmp/edge-secondscreen-profile';
fs.rmSync(profile, { recursive: true, force: true });

const child = spawn(edge, [
  '--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
  '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
  '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', url,
], { stdio: ['ignore', 'ignore', 'pipe'] });
let stderr = '';
child.stderr.on('data', (d) => { stderr += d.toString(); });

async function waitTarget() {
  for (let i = 0; i < 80; i++) {
    try {
      const response = await fetch(`http://127.0.0.1:${port}/json`);
      const list = await response.json();
      const urlPort = new URL(url).port;
      const page = list.find((t) => t.type === 'page' && t.url.includes(`:${urlPort}/`) && t.url.includes('?'));
      if (page) return page;
    } catch {}
    await new Promise((r) => setTimeout(r, 200));
  }
  throw new Error('no page target; stderr=' + stderr.slice(-2000));
}

let target;
try {
  target = await waitTarget();
} catch (e) {
  console.error(e.message);
  child.kill('SIGKILL');
  process.exit(1);
}

const ws = new WebSocket(target.webSocketDebuggerUrl);
let nextId = 0;
const pending = new Map();
ws.onmessage = (event) => {
  const msg = JSON.parse(event.data);
  if (msg.id && pending.has(msg.id)) {
    const { resolve, reject } = pending.get(msg.id);
    pending.delete(msg.id);
    if (msg.error) reject(new Error(JSON.stringify(msg.error))); else resolve(msg.result);
  } else if (msg.method === 'Runtime.consoleAPICalled') {
    console.log('[console]', msg.params.args.map((a) => a.value ?? a.description).join(' '));
  } else if (msg.method === 'Runtime.exceptionThrown') {
    console.log('[exception]', msg.params.exceptionDetails.text, msg.params.exceptionDetails.exception?.description || '');
  }
};
await new Promise((resolve, reject) => { ws.onopen = resolve; ws.onerror = reject; });

function send(method, params = {}) {
  return new Promise((resolve, reject) => {
    const id = ++nextId;
    pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params }));
  });
}

await send('Runtime.enable');
await send('Page.enable');
await new Promise((r) => setTimeout(r, 8000));

const expr = `JSON.stringify((() => {
  const v = document.getElementById('screen');
  const b = [];
  for (let i = 0; i < v.buffered.length; i++) b.push([v.buffered.start(i), v.buffered.end(i)]);
  return {
    title: document.title,
    overlayHidden: document.getElementById('overlay').classList.contains('hidden'),
    readyState: v.readyState, videoWidth: v.videoWidth, videoHeight: v.videoHeight,
    paused: v.paused, currentTime: v.currentTime, buffered: b,
    error: v.error ? { code: v.error.code, message: v.error.message } : null,
    stats: document.getElementById('stats').textContent,
    mediaSource: typeof MediaSource, managed: typeof ManagedMediaSource,
    codecSupported: typeof MediaSource !== 'undefined' && MediaSource.isTypeSupported('video/mp4; codecs="avc1.640033"'),
  };
})())`;
const result = await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true });
console.log('INFO', result.result?.value);
const shot = await send('Page.captureScreenshot', { format: 'png' });
fs.writeFileSync('/tmp/secondscreen-edge.png', Buffer.from(shot.data, 'base64'));
console.log('screenshot: /tmp/secondscreen-edge.png');
// Also grab the decoded video frame directly via canvas (bypasses page compositing).
const canvasExpr = `(() => {
  const v = document.getElementById('screen');
  if (!v.videoWidth) return '';
  const c = document.createElement('canvas');
  c.width = v.videoWidth; c.height = v.videoHeight;
  c.getContext('2d').drawImage(v, 0, 0, c.width, c.height);
  return c.toDataURL('image/png');
})()`;
const frame = await send('Runtime.evaluate', { expression: canvasExpr, returnByValue: true });
if (frame.result?.value) {
  fs.writeFileSync('/tmp/secondscreen-video-frame.png', Buffer.from(frame.result.value.split(',')[1], 'base64'));
  console.log('video frame: /tmp/secondscreen-video-frame.png');
} else {
  console.log('no video frame available');
}

ws.close();
child.kill('SIGTERM');
setTimeout(() => process.exit(0), 600);
