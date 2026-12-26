// Live browser continuity test for in-process low-impact fps changes:
// one headless Edge active viewer stays connected and continues decoding frames
// across 60->30->60 toggles, including under CDP slow-network and 6x CPU-throttling.
// Usage: node bench/fps-continuity-browser.mjs [binary] [jsonOut]
import { spawn, execSync } from 'node:child_process';
import fs from 'node:fs';

const ROOT = new URL('..', import.meta.url).pathname;
const binary = process.argv[2] || `${ROOT}.build/release/SecondScreen`;
const jsonOut = process.argv[3] || `${ROOT}bench/results/10wh-inprocess-fps-continuity.json`;
const EDGE = '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge';
const LOG = '/tmp/10wh-fps-continuity.log';
const CONDITIONS = '/tmp/10wh-fps-conditions';
const HTTP_PORT = 20187, WS_PORT = 20188, CODE = '123456';
const CDP_PORT = 20190;
const PROFILE = '/tmp/edge-10wh-fps-continuity';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const readLog = () => { try { return fs.readFileSync(LOG, 'utf8'); } catch { return ''; } };
const count = (s, n) => s.split(n).length - 1;
const mark = () => readLog().length;
async function waitLog(desc, pred, timeout = 8000, from = 0) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeout) {
    const d = readLog().slice(from);
    if (pred(d)) return { ms: Date.now() - t0, delta: d };
    await sleep(20);
  }
  throw new Error(`timeout ${desc}; log tail=${readLog().slice(-1200)}`);
}
const results = { binary, startedAt: new Date().toISOString(), toggles: [] };
let host = null, edge = null, cursor = null, cdp = null;
try {
  if (execSync('pgrep -x SecondScreen || true', { encoding: 'utf8' }).trim()) throw new Error('another SecondScreen running');
  try { fs.unlinkSync(LOG); } catch {}
  fs.writeFileSync(CONDITIONS, 'nominal\n');
  host = spawn(binary, [
    '--access-code', CODE, '--http-port', String(HTTP_PORT), '--ws-port', String(WS_PORT),
    '--name', 'FpsContinuity', '--no-arrange', '--no-auto-size', '--width', '1194', '--height', '834', '--scale', '2',
    '--stream-scale', '0.5', '--codec', 'h264',
  ], { env: { ...process.env, SECONDSCREEN_NO_UI: '1', SECONDSCREEN_LOG: LOG, SECONDSCREEN_VIRTUAL_SERIAL: '20', SECONDSCREEN_TEST_HOOKS: '1', SECONDSCREEN_TEST_CONDITIONS_FILE: CONDITIONS }, stdio: ['ignore', 'ignore', 'ignore'] });
  const pid = host.pid;
  results.pid = pid;
  await waitLog('initial warm anchor', (t) => t.includes('warm anchor cached') && t.includes('capture running') && t.includes('H.264 encoder ready: 1194x834 @60Hz'), 15000);

  fs.rmSync(PROFILE, { recursive: true, force: true });
  edge = spawn(EDGE, [
    '--headless=new', `--remote-debugging-port=${CDP_PORT}`, `--user-data-dir=${PROFILE}`,
    '--no-first-run', '--no-default-browser-check', '--autoplay-policy=no-user-gesture-required',
    '--window-size=1194,834', '--hide-scrollbars', '--mute-audio', '--disable-background-timer-throttling', 'about:blank',
  ], { stdio: ['ignore', 'ignore', 'ignore'] });
  let target = null;
  for (let i = 0; i < 120 && !target; i++) {
    try {
      const list = await (await fetch(`http://127.0.0.1:${CDP_PORT}/json`, { signal: AbortSignal.timeout(800) })).json();
      target = list.find((t) => t.type === 'page');
    } catch {}
    if (!target) await sleep(50);
  }
  if (!target) throw new Error('no CDP target');
  cdp = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise((res, rej) => { cdp.onopen = res; cdp.onerror = rej; });
  let id = 0; const pending = new Map(); const cdpErrors = [];
  cdp.onmessage = (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) { const p = pending.get(m.id); pending.delete(m.id); m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result); }
    else if (m.method === 'Runtime.exceptionThrown') cdpErrors.push(m.params.exceptionDetails.text);
    else if (m.method === 'Runtime.consoleAPICalled' && m.params.type === 'error') cdpErrors.push(m.params.args.map((a) => a.value ?? a.description).join(' '));
  };
  const send = (method, params = {}) => new Promise((res, rej) => { const n = ++id; pending.set(n, { res, rej }); cdp.send(JSON.stringify({ id: n, method, params })); });
  const ev = async (expr) => { const r = await send('Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true }); return r.result?.value; };
  await send('Page.enable'); await send('Runtime.enable'); await send('Network.enable');
  await send('Page.addScriptToEvaluateOnNewDocument', { source: `(() => {
    window.__probe = { wsCreated: 0, wsClosed: 0, frames: [], playingAt: null, errors: [] };
    const OrigWS = window.WebSocket;
    class ProbeWS extends OrigWS {
      constructor(...args) {
        super(...args);
        window.__probe.wsCreated++;
        this.addEventListener('close', () => { window.__probe.wsClosed++; });
      }
    }
    window.WebSocket = ProbeWS;
    window.addEventListener('error', (e) => window.__probe.errors.push(String(e.message)));
    window.addEventListener('unhandledrejection', (e) => window.__probe.errors.push(String(e.reason)));
    const hook = () => {
      const v = document.getElementById('screen');
      if (!v || v.__hooked) return;
      v.__hooked = true;
      v.addEventListener('playing', () => { if (!window.__probe.playingAt) window.__probe.playingAt = performance.now(); });
      const loop = (now, meta) => { window.__probe.frames.push({ at: performance.now(), mediaTime: meta.mediaTime }); v.requestVideoFrameCallback(loop); };
      v.requestVideoFrameCallback(loop);
    };
    new MutationObserver(hook).observe(document.documentElement || document, { childList: true, subtree: true });
    document.addEventListener('DOMContentLoaded', hook);
  })();` });
  await send('Page.navigate', { url: `http://127.0.0.1:${HTTP_PORT}/?k=${CODE}&autostart=1&gw=1194&gh=834&gdpr=2` });
  let initialState = null;
  for (let i = 0; i < 200; i++) {
    const s = JSON.parse(await ev(`JSON.stringify((() => { const v=document.getElementById('screen'); return { p: window.__probe, ct: v?.currentTime||0, rs: v?.readyState||0, paused: v?.paused, vw: v?.videoWidth, vh: v?.videoHeight }; })())`) || '{}');
    if (s.p && s.p.frames.length > 0 && s.rs >= 2) { initialState = s; break; }
    await sleep(40);
  }
  if (!initialState) throw new Error('browser did not present initial frame');
  results.initial = { frames: initialState.p.frames.length, ct: initialState.ct, rs: initialState.rs, paused: initialState.paused, wsCreated: initialState.p.wsCreated };

  // Cursor motion generates continuous live frames so we can confirm decode resumes/continues.
  cursor = spawn('swift', [`${ROOT}/bench/cursor-activity.swift`, '22'], { stdio: 'ignore' });
  await sleep(600);

  const getState = async () => JSON.parse(await ev(`JSON.stringify((() => { const v=document.getElementById('screen'); const p=window.__probe; return { frames: p.frames.length, ct: v?.currentTime||0, rs: v?.readyState||0, paused: v?.paused, wsCreated: p.wsCreated, wsClosed: p.wsClosed, errors: p.errors, buffered: v && v.buffered.length ? v.buffered.end(v.buffered.length-1) : 0 }; })())`) || '{}');
  const starts0 = count(readLog(), 'SecondScreen starting');
  const displayId0 = (readLog().match(/virtual display created: id=(\d+)/) || [])[1];

  async function toggle(label, expectedFrom, expectedTo, extraLog) {
    const before = await getState();
    const m = mark();
    const t0 = Date.now();
    process.kill(pid, 'SIGUSR1');
    const w = await waitLog(`${label} rate update`, (d) => d.includes(`frame rate updated in-process: ${expectedFrom} → ${expectedTo} fps`) && d.includes('virtual display refresh updated') && d.includes(`encoder frame rate updated: 1194x834 @${expectedTo}Hz`) && d.includes(`capture frame rate updated: display ${displayId0} at 1194x834 @${expectedTo}Hz`), 6000, m);
    const updateMs = Date.now() - t0;
    await sleep(2200);
    const after = await getState();
    const log = readLog();
    const delta = log.slice(m);
    const rec = {
      label, from: expectedFrom, to: expectedTo, updateMs, logMs: w.ms,
      before, after,
      framesAdvanced: after.frames > before.frames,
      currentTimeAdvanced: after.ct > before.ct + 0.05,
      wsCreated: after.wsCreated, wsClosed: after.wsClosed,
      reexecs: count(log, 'SecondScreen starting') - starts0,
      displayIdsAdded: ((delta.match(/virtual display created:/g) || []).length),
      clientLeftLines: (delta.match(/client left /g) || []).length,
      pageErrors: [...(after.errors || []), ...cdpErrors],
      readyState: after.rs, paused: after.paused,
    };
    results.toggles.push(rec);
    if (rec.reexecs !== 0) throw new Error(`${label}: re-exec occurred`);
    if (rec.wsClosed !== 0 || rec.wsCreated !== 1) throw new Error(`${label}: websocket reconnected/closed`);
    if (rec.clientLeftLines !== 0) throw new Error(`${label}: server logged client left`);
    if (!rec.framesAdvanced || !rec.currentTimeAdvanced) throw new Error(`${label}: video stopped advancing`);
    if (rec.readyState < 2 || rec.paused) throw new Error(`${label}: video not playing`);
    if (rec.pageErrors.length) throw new Error(`${label}: page errors ${JSON.stringify(rec.pageErrors)}`);
  }

  await toggle('motion-on', 60, 30);
  await toggle('motion-off', 30, 60);

  // Slow network condition: 1.5 Mbps / 120 ms RTT via CDP throttling.
  await send('Network.emulateNetworkConditions', { offline: false, latency: 120, downloadThroughput: 187500, uploadThroughput: 187500 });
  await sleep(800);
  await toggle('slow-network-on', 60, 30);
  await toggle('slow-network-off', 30, 60);
  await send('Network.emulateNetworkConditions', { offline: false, latency: 0, downloadThroughput: -1, uploadThroughput: -1 });

  // Old/low-end device condition: 6x CPU throttling.
  await send('Emulation.setCPUThrottlingRate', { rate: 6 });
  await sleep(600);
  await toggle('old-device-on', 60, 30);
  await toggle('old-device-off', 30, 60);
  await send('Emulation.setCPUThrottlingRate', { rate: 1 });

  const finalLog = readLog();
  results.final = {
    health: await (await fetch(`http://127.0.0.1:${HTTP_PORT}/healthz`)).text(),
    starts: count(finalLog, 'SecondScreen starting'),
    displayIds: [...finalLog.matchAll(/virtual display created: id=(\d+)/g)].map((m) => m[1]),
    pageErrors: cdpErrors,
    pidAlive: (() => { try { process.kill(pid, 0); return true; } catch { return false; } })(),
  };
  results.ok = results.toggles.length === 6 && results.final.starts === starts0 && results.final.displayIds.length === 1 && results.final.pidAlive && cdpErrors.length === 0;
} catch (e) {
  results.ok = false;
  results.error = String(e && e.stack || e);
} finally {
  try { cursor?.kill('SIGTERM'); } catch {}
  try { cdp?.close(); } catch {}
  try { edge?.kill('SIGTERM'); } catch {}
  await sleep(250);
  try { if (edge && edge.exitCode === null) edge.kill('SIGKILL'); } catch {}
  try { execSync("pkill -9 -f '/tmp/edge-10wh-fps-continuity' || true"); } catch {}
  if (host) {
    try { host.kill('SIGTERM'); } catch {}
    await sleep(700);
    try { host.kill('SIGKILL'); } catch {}
  }
  try { fs.unlinkSync(CONDITIONS); } catch {}
  await sleep(250);
}
fs.writeFileSync(jsonOut, JSON.stringify(results, null, 2));
console.log(JSON.stringify({ ok: results.ok, error: results.error, initial: results.initial, toggles: results.toggles.map((t) => ({ label: t.label, updateMs: t.updateMs, framesAdvanced: t.framesAdvanced, ctAdvanced: t.currentTimeAdvanced, wsClosed: t.wsClosed, wsCreated: t.wsCreated, reexecs: t.reexecs, clientLeftLines: t.clientLeftLines, readyState: t.readyState, pageErrors: t.pageErrors })), final: results.final }, null, 2));
process.exit(results.ok ? 0 : 1);
