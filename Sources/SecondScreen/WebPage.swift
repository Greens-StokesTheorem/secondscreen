import Foundation

/// The browser client. Everything is inline so the Mac only has to serve one plain-HTTP
/// response; the WebSocket port is templated in at startup.
///
/// v2 client optimizations:
/// - **Passive prewarm:** the page opens the WebSocket immediately and asks for the
///   cached init + keyframe before the user taps. The first frame is decoded and ready
///   behind the start overlay. Tapping hides the overlay instantly and sends
///   `{"type":"activate"}` to start live frames — no round-trip in the tap path.
/// - **Sparse-stream aware:** idle screens arrive as a 1 fps heartbeat; tuning is
///   skipped until activation, runs immediately on every SourceBuffer update, and
///   HUD/DOM writes happen only while the HUD is actually visible.
/// - HUD and overlay use `display:none` when hidden, so no translucent full-screen
///   compositing layers linger while watching.
enum WebPage {
    static func html(wsPort: UInt16, name: String, codeRequired: Bool = true, numericCode: Bool = false) -> Data {
        let nameJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: [name]),
           let array = String(data: data, encoding: .utf8),
           array.count >= 2 {
            nameJSON = String(array.dropFirst().dropLast())
        } else {
            nameJSON = "\"SecondScreen\""
        }
        let page = template
            .replacingOccurrences(of: "__WS_PORT__", with: String(wsPort))
            .replacingOccurrences(of: "__NAME_JSON__", with: nameJSON)
            .replacingOccurrences(of: "__CODE_REQUIRED__", with: codeRequired ? "true" : "false")
            .replacingOccurrences(of: "__NUMERIC_CODE__", with: numericCode ? "true" : "false")
        return Data(page.utf8)
    }

    private static let template = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="theme-color" content="#05070b">
<title>SecondScreen</title>
<style>
  :root {
    color-scheme: dark;
    --bg: #05070b;
    --fg: #eef2f8;
    --muted: #98a2b3;
    --blue: #6aa8ff;
    --panel: rgba(11, 14, 21, .72);
    --border: rgba(255, 255, 255, .1);
  }
  * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
  html, body {
    margin: 0; height: 100%; background: var(--bg); color: var(--fg);
    overflow: hidden; overscroll-behavior: none;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
    -webkit-user-select: none; user-select: none;
  }
  #screen {
    position: fixed; inset: 0; width: 100vw; height: 100vh; height: 100dvh;
    object-fit: contain; background: #000; display: block;
  }
  #overlay {
    position: fixed; inset: 0; z-index: 10; display: flex; align-items: center; justify-content: center;
    padding: 24px;
    background: radial-gradient(90% 70% at 50% 28%, rgba(27, 39, 64, .74), rgba(5, 7, 11, .94));
    -webkit-backdrop-filter: blur(20px) saturate(1.2); backdrop-filter: blur(20px) saturate(1.2);
  }
  #overlay.hidden { display: none; }
  .card {
    width: min(92vw, 430px); padding: 28px 26px 24px; text-align: center;
    background: var(--panel); border: 1px solid var(--border); border-radius: 24px;
    box-shadow: 0 24px 80px rgba(0, 0, 0, .55), inset 0 1px 0 rgba(255, 255, 255, .06);
  }
  .logo { position: relative; width: 58px; height: 40px; margin: 0 auto 18px; }
  .logo::before, .logo::after {
    content: ""; position: absolute; border-radius: 7px; border: 1.5px solid rgba(238, 242, 248, .82);
  }
  .logo::before { inset: 0 12px 12px 0; background: rgba(106, 168, 255, .16); }
  .logo::after { inset: 12px 0 0 12px; border-color: rgba(106, 168, 255, .95); background: rgba(5, 7, 11, .55); }
  h1 { margin: 0 0 7px; font-size: 22px; font-weight: 650; letter-spacing: -.02em; }
  #ov-msg { margin: 0; color: var(--muted); font-size: 15px; line-height: 1.45; }
  #code-form { margin-top: 22px; display: flex; flex-direction: column; gap: 10px; }
  #code-input {
    width: 100%; border: 1px solid var(--border); border-radius: 14px; padding: 13px 15px;
    background: rgba(255, 255, 255, .07); color: var(--fg); font: inherit; font-size: 19px;
    font-weight: 600; text-align: center; letter-spacing: .12em; outline: none;
    -webkit-user-select: text; user-select: text; -webkit-appearance: none; appearance: none;
  }
  #code-input::placeholder { color: #7f8a9b; font-weight: 500; letter-spacing: .02em; }
  #code-input:focus { border-color: rgba(106, 168, 255, .85); box-shadow: 0 0 0 3px rgba(106, 168, 255, .18); }
  #code-input.hidden { display: none; }
  #ov-btn {
    width: 100%; border: 0; border-radius: 999px; padding: 14px 18px;
    font: inherit; font-size: 16px; font-weight: 600; color: #04101f; cursor: pointer;
    background: linear-gradient(180deg, #95c5ff, #6aa8ff);
    box-shadow: 0 10px 28px rgba(106, 168, 255, .32);
  }
  #ov-btn:active { transform: scale(.985); }
  #ov-hint { margin-top: 16px; color: #7f8a9b; font-size: 12.5px; line-height: 1.45; }
  #hud {
    position: fixed; z-index: 20; left: 50%; transform: translateX(-50%);
    top: max(14px, env(safe-area-inset-top));
    display: none; align-items: center; gap: 10px;
    max-width: calc(100vw - 24px); padding: 8px 10px 8px 14px; white-space: nowrap;
    background: rgba(8, 11, 17, .82); border: 1px solid var(--border); border-radius: 999px;
    -webkit-backdrop-filter: blur(16px); backdrop-filter: blur(16px);
    font-size: 13px; color: #dbe3ef;
  }
  #hud.visible { display: flex; }
  #hud-dot {
    width: 8px; height: 8px; border-radius: 50%; flex: none; background: #59d38c;
    box-shadow: 0 0 10px rgba(89, 211, 140, .8);
  }
  #hud-dot.off { background: #ffb454; box-shadow: 0 0 10px rgba(255, 180, 84, .7); }
  #stats { font-variant-numeric: tabular-nums; color: #b6c0cf; overflow: hidden; text-overflow: ellipsis; }
  #fs-btn {
    flex: none; border: 1px solid var(--border); border-radius: 999px; padding: 6px 12px;
    background: rgba(255, 255, 255, .07); color: var(--fg); font: inherit; font-size: 13px; font-weight: 550;
    cursor: pointer;
  }
  #fs-btn:active { background: rgba(255, 255, 255, .14); }
</style>
</head>
<body>
<video id="screen" muted playsinline preload="auto" disablepictureinpicture></video>

<div id="overlay">
  <div class="card">
    <div class="logo"></div>
    <h1 id="ov-title">SecondScreen</h1>
    <p id="ov-msg">Tap to connect to your Mac.</p>
    <form id="code-form" autocomplete="off">
      <input id="code-input" class="hidden" type="text" placeholder="Access code" maxlength="64"
             autocapitalize="off" autocomplete="off" autocorrect="off" spellcheck="false"
             enterkeyhint="go" aria-label="Access code">
      <button id="ov-btn" class="primary" type="submit">Tap to connect</button>
    </form>
    <div id="ov-hint">On iPad: Share → Add to Home Screen for a chrome-free fullscreen.</div>
  </div>
</div>

<div id="hud">
  <span id="hud-dot" class="off"></span>
  <span id="stats">connecting…</span>
  <button id="fs-btn" type="button">Fullscreen</button>
</div>

<script>
(() => {
  'use strict';

  const WS_PORT = __WS_PORT__;
  const SCREEN_NAME = __NAME_JSON__;
  const CODE_REQUIRED = __CODE_REQUIRED__;
  const NUMERIC_CODE = __NUMERIC_CODE__;
  const STORAGE_KEY = 'secondscreen.accessCode';
  const AUTOSTART = new URLSearchParams(location.search).has('autostart');
  // Test-only override (?nohevc=1) lets automated live tests force the HEVC ->
  // H.264 fallback path even in a browser that supports HEVC MSE.
  const FORCE_NO_HEVC = new URLSearchParams(location.search).has('nohevc');

  // Access codes accepted by the Mac are remembered in this browser so reopening
  // the bare URL (or reloading the Home Screen page) doesn't ask again while the Mac
  // keeps the same code. Stale saved codes are cleared on an auth error.
  function readSavedCode() {
    try {
      const value = localStorage.getItem(STORAGE_KEY) || '';
      return value.length >= 1 && value.length <= 64 ? value.trim() : '';
    } catch (_) {
      return '';
    }
  }

  function saveCode(code) {
    if (!CODE_REQUIRED || !code) return;
    try {
      if (localStorage.getItem(STORAGE_KEY) !== code) {
        localStorage.setItem(STORAGE_KEY, code);
      }
    } catch (_) {}
  }

  function clearSavedCode(code) {
    if (!code) return;
    try {
      if (localStorage.getItem(STORAGE_KEY) === code) {
        localStorage.removeItem(STORAGE_KEY);
      }
    } catch (_) {}
  }

  let TOKEN = (new URLSearchParams(location.search).get('k') || '') ||
              (CODE_REQUIRED ? readSavedCode() : '');
  if (!CODE_REQUIRED) TOKEN = '';

  const video = document.getElementById('screen');
  const overlay = document.getElementById('overlay');
  const ovTitle = document.getElementById('ov-title');
  const ovMsg = document.getElementById('ov-msg');
  const ovBtn = document.getElementById('ov-btn');
  const ovHint = document.getElementById('ov-hint');
  const codeForm = document.getElementById('code-form');
  const codeInput = document.getElementById('code-input');
  const hud = document.getElementById('hud');
  const hudDot = document.getElementById('hud-dot');
  const statsEl = document.getElementById('stats');
  const fsBtn = document.getElementById('fs-btn');

  let ws = null;
  let joined = false;
  let socketPassive = false;
  let userStarted = false;
  let authFailed = false;
  let codeEntryMode = false;
  let reconnectTimer = null;
  let reconnectWhenVisible = false;
  let failedConnects = 0;
  let hudVisible = false;
  let hudHideTimer = null;
  let lastGeometryKey = '';
  let geometryReportTimer = null;
  // Codec negotiation (host --codec auto): a page whose MSE rejects HEVC sends a
  // fallback request and waits for the host to restart with H.264.
  var hostAutoCodec = false;
  var codecFallbackPending = false;
  var fallbackRequested = false;

  // Panel geometry reported to the host for auto-fit. Optional query overrides
  // (?gw=&gh=&gdpr=) pin a test geometry without changing the real screen path.
  function currentGeometry() {
    const params = new URLSearchParams(location.search);
    const fw = Number(params.get('gw') || 0);
    const fh = Number(params.get('gh') || 0);
    const fd = Number(params.get('gdpr') || 0);
    let w, h, dpr;
    if (fw >= 200 && fh >= 200 && fd >= 0.5) {
      w = fw; h = fh; dpr = fd;
    } else {
      dpr = Number(window.devicePixelRatio) || 1;
      const sw = Number(screen.width) || 0;
      const sh = Number(screen.height) || 0;
      const vw = Number(window.innerWidth) || 0;
      const vh = Number(window.innerHeight) || 0;
      // Some iPad configurations report screen.width/height in the panel's fixed
      // portrait order even while the tablet is held in landscape (and vice versa).
      // screen.orientation (with the visible viewport as fallback for older Safari)
      // decides which way to orient the panel's long/short sides for the display.
      let landscape;
      if (screen.orientation && typeof screen.orientation.type === 'string' &&
          (screen.orientation.type.indexOf('landscape') === 0 ||
           screen.orientation.type.indexOf('portrait') === 0)) {
        landscape = screen.orientation.type.indexOf('landscape') === 0;
      } else if (vw >= 200 && vh >= 200 && Math.abs(vw - vh) >= 80) {
        landscape = vw > vh;
      } else {
        landscape = sw >= sh;
      }
      if (sw >= 200 && sh >= 200) {
        const longSide = Math.max(sw, sh);
        const shortSide = Math.min(sw, sh);
        w = landscape ? longSide : shortSide;
        h = landscape ? shortSide : longSide;
      } else {
        w = Math.max(640, vw || 1194);
        h = Math.max(480, vh || 834);
      }
    }
    dpr = Math.max(0.5, Math.min(4, dpr));
    return {
      width: Math.max(200, Math.round(w)),
      height: Math.max(200, Math.round(h)),
      dpr: Math.round(dpr * 100) / 100,
    };
  }

  function reportGeometry() {
    if (!ws || ws.readyState !== WebSocket.OPEN || !joined) return;
    const g = currentGeometry();
    const key = g.width + 'x' + g.height + '@' + g.dpr;
    if (key === lastGeometryKey) return;
    lastGeometryKey = key;
    send({ type: 'geometry', geometry: g });
    macLog('geometry -> ' + key);
  }

  function scheduleGeometryReport(delay) {
    clearTimeout(geometryReportTimer);
    geometryReportTimer = setTimeout(reportGeometry, delay);
  }

  let mediaSource = null;
  let sourceBuffer = null;
  let srcURL = null;
  let codec = null;
  let initSegment = null;
  let mediaGeneration = 0;
  let queue = [];
  let waitingForKey = true;
  let appendErrorLogged = false;
  // One hard catch-up seek per media session (from the primed anchor or after a
  // sync/reset); afterwards use gentle playbackRate catch-up and reserve seeking
  // for large drift so Safari is not forced to re-seek the decoder constantly.
  let caughtUp = false;
  // Playback stall recovery: if currentTime stops advancing while future frames
  // are buffered (a decoder/MSE hiccup, not a static idle screen), nudge playback
  // once and then reset the MediaSource + request a fresh keyframe.
  let lastProgressCt = 0;
  let lastProgressAt = performance.now();
  let stallAttempts = 0;

  let framesInWindow = 0;
  let bytesInWindow = 0;
  let fps = 0;
  let mbps = 0;
  let windowStart = performance.now();
  let lastMessageAt = performance.now();
  let lastStatsSentAt = 0;

  function macLog(message, level) {
    console.log(message);
    if (ws && ws.readyState === WebSocket.OPEN) {
      try { ws.send(JSON.stringify({ type: 'log', message: String(message), level: level || 'info' })); } catch (_) {}
    }
  }

  function send(obj) {
    if (ws && ws.readyState === WebSocket.OPEN) {
      try { ws.send(JSON.stringify(obj)); } catch (_) {}
    }
  }

  function showOverlay(title, message, buttonText, hintText) {
    hideHud();
    codeEntryMode = false;
    codeInput.classList.add('hidden');
    ovTitle.textContent = title;
    ovMsg.textContent = message;
    if (buttonText) {
      ovBtn.style.display = '';
      ovBtn.textContent = buttonText;
    } else {
      ovBtn.style.display = 'none';
    }
    ovHint.textContent = hintText || '';
    ovHint.style.display = hintText ? '' : 'none';
    overlay.classList.remove('hidden');
  }

  // Overlay state where the user types the code printed in the Mac's menu bar / log
  // instead of needing a ?k=... link. Used when the bare URL is opened or when a
  // previous code was rejected (e.g. after the Mac app restarted with a new code).
  function showCodeEntry(title, message, prefill, shouldFocus) {
    showOverlay(title, message, 'Connect',
                'Open the SecondScreen menu-bar icon on your Mac to see the current access code.');
    codeEntryMode = true;
    codeInput.classList.remove('hidden');
    codeInput.value = prefill || '';
    if (shouldFocus) {
      try { codeInput.focus(); codeInput.select(); } catch (_) {}
    }
  }

  function hideOverlay() {
    codeEntryMode = false;
    overlay.classList.add('hidden');
  }

  function updateHudDom() {
    if (!hudVisible) return;
    const online = ws && ws.readyState === WebSocket.OPEN;
    hudDot.classList.toggle('off', !online);
    let lagMs = null;
    if (video.buffered.length) {
      const end = video.buffered.end(video.buffered.length - 1);
      lagMs = Math.max(0, end - video.currentTime) * 1000;
    }
    if (!online) {
      statsEl.textContent = userStarted ? 'reconnecting…' : 'not connected';
    } else if (lagMs === null) {
      statsEl.textContent = 'waiting for first frame…';
    } else {
      const rate = fps >= 5 ? Math.round(fps) + ' fps' : 'idle';
      statsEl.textContent = rate + ' · ' + mbps.toFixed(1) + ' Mb/s · ' + Math.round(lagMs) + ' ms';
    }
  }

  function showHud() {
    hudVisible = true;
    hud.classList.add('visible');
    updateHudDom();
    clearTimeout(hudHideTimer);
    hudHideTimer = setTimeout(hideHud, 4000);
  }

  function hideHud() {
    hudVisible = false;
    hud.classList.remove('visible');
    clearTimeout(hudHideTimer);
    hudHideTimer = null;
  }

  // Called when the init codec is rejected by MediaSource. In --codec auto mode,
  // ask the host to switch to H.264; otherwise show the normal cannot-play overlay.
  function browserSupportsCodec(codecName) {
    const MS = window.MediaSource || window.ManagedMediaSource;
    if (!MS) return false;
    if (FORCE_NO_HEVC && /^hvc1|^hev1/i.test(codecName)) return false;
    return MS.isTypeSupported('video/mp4; codecs="' + codecName + '"');
  }

  function requestCodecFallback(codecName, detail) {
    if (fallbackRequested || !hostAutoCodec) {
      macLog('codec not supported: ' + codecName, 'error');
      showOverlay('Cannot play video', detail || ('This browser cannot decode ' + codecName + '.'), null, '');
      return false;
    }
    fallbackRequested = true;
    codecFallbackPending = true;
    macLog('codec not supported: ' + codecName + '; requesting H.264 fallback', 'error');
    send({ type: 'fallback', codec: 'h264' });
    showOverlay('Switching codec…',
                'This browser cannot decode ' + codecName + '; reconnecting with H.264.',
                null, '');
    return true;
  }

  // ───────────── MediaSource plumbing ─────────────

  function resetMedia() {
    mediaGeneration++;
    if (sourceBuffer) {
      sourceBuffer.onupdateend = null;
      sourceBuffer.onerror = null;
    }
    sourceBuffer = null;
    if (mediaSource) {
      try { if (mediaSource.readyState === 'open') mediaSource.endOfStream(); } catch (_) {}
    }
    mediaSource = null;
    if (srcURL) {
      try { URL.revokeObjectURL(srcURL); } catch (_) {}
      srcURL = null;
    }
    try {
      video.removeAttribute('src');
      video.srcObject = null;
      video.load();
    } catch (_) {}
    queue = [];
    waitingForKey = true;
    appendErrorLogged = false;
    caughtUp = false;
    lastProgressCt = 0;
    lastProgressAt = performance.now();
    stallAttempts = 0;
  }

  function createMediaSource() {
    const MS = window.MediaSource || window.ManagedMediaSource;
    if (!MS) {
      macLog('MediaSource is not available in this browser', 'error');
      showOverlay('Cannot play video', 'This browser does not support Media Source Extensions.', null, '');
      return;
    }
    const gen = mediaGeneration;
    let ms;
    try {
      ms = new MS();
    } catch (e) {
      macLog('MediaSource construction failed: ' + e.message, 'error');
      showOverlay('Cannot play video', 'MediaSource could not be created.', null, '');
      return;
    }
    mediaSource = ms;
    video.disableRemotePlayback = true;
    if (window.ManagedMediaSource && ms instanceof window.ManagedMediaSource) {
      video.srcObject = ms;
    } else {
      srcURL = URL.createObjectURL(ms);
      video.src = srcURL;
    }

    ms.addEventListener('sourceopen', () => {
      if (gen !== mediaGeneration || ms !== mediaSource) return;
      try {
        const sb = ms.addSourceBuffer('video/mp4; codecs="' + codec + '"');
        try { sb.mode = 'sequence'; } catch (e) { macLog('sequence mode unavailable: ' + e.message); }
        sb.addEventListener('updateend', onUpdateEnd);
        sb.addEventListener('error', () => { macLog('SourceBuffer error event', 'error'); });
        sourceBuffer = sb;
        if (initSegment) queue.unshift(initSegment);
        pump();
        if (userStarted) video.play().catch(() => {});
        macLog('MediaSource open: ' + codec);
      } catch (e) {
        requestCodecFallback(codec, 'Codec not accepted: ' + codec + ' (' + e.message + ')');
      }
    }, { once: true });
  }

  function onUpdateEnd() {
    if (!sourceBuffer || !mediaSource || mediaSource.readyState !== 'open') return;
    tune();
    if (queue.length === 0 && sourceBuffer.buffered.length) {
      const start = sourceBuffer.buffered.start(0);
      if (video.currentTime - start > 12) {
        const end = sourceBuffer.buffered.end(sourceBuffer.buffered.length - 1);
        const cut = Math.min(video.currentTime - 4, end - 1);
        if (cut > start) {
          try { sourceBuffer.remove(start, cut); return; } catch (_) {}
        }
      }
    }
    pump();
  }

  function pump() {
    if (!sourceBuffer || !mediaSource || mediaSource.readyState !== 'open' || sourceBuffer.updating || queue.length === 0) return;
    const segment = queue.shift();
    try {
      sourceBuffer.appendBuffer(segment);
    } catch (e) {
      queue.unshift(segment);
      if (!appendErrorLogged) {
        appendErrorLogged = true;
        macLog('appendBuffer failed: ' + e.name + ' ' + e.message, 'error');
      }
      if (e && e.name === 'QuotaExceededError' && sourceBuffer.buffered.length && video.currentTime > 2) {
        try { sourceBuffer.remove(0, video.currentTime - 1); return; } catch (_) {}
      }
      if (queue.length > 8) {
        resetMedia();
        createMediaSource();
        send({ type: 'sync' });
      }
    }
  }

  // ───────────── Packets from the Mac ─────────────

  function handleInit(bytes) {
    if (bytes.length < 10) return;
    const len = bytes[1];
    if (bytes.length < 2 + len + 8) return;
    const newCodec = new TextDecoder().decode(bytes.subarray(2, 2 + len));
    const newInit = bytes.slice(2 + len);
    if (!browserSupportsCodec(newCodec)) {
      requestCodecFallback(newCodec, 'This browser cannot decode ' + newCodec + '.');
      return;
    }
    const changed = newCodec !== codec;
    codec = newCodec;
    initSegment = newInit;
    resetMedia();
    waitingForKey = true;
    createMediaSource();
    if (changed) macLog('init: codec=' + codec + ', init=' + newInit.length + ' bytes');
  }

  function handleFrame(bytes) {
    if (bytes.length < 2) return;
    const isKey = bytes[1] === 1;
    if (waitingForKey && !isKey) return;

    if (queue.length > 80) {
      // We fell behind. Start clean and wait for the next keyframe.
      macLog('queue overflow; resyncing', 'error');
      const wantedKey = isKey;
      resetMedia();
      createMediaSource();
      send({ type: 'sync' });
      if (!wantedKey) return;
    }

    const wasWaiting = waitingForKey;
    waitingForKey = false;
    queue.push(bytes.subarray(2));
    pump();

    if (wasWaiting && userStarted) {
      hideOverlay();
      showHud();
      video.play().catch(() => {});
    }
  }

  // ───────────── Latency control ─────────────

  function tune() {
    if (!userStarted || !video || !video.buffered.length) return;
    // Chromium (and sometimes WebKit) can leave a muted MSE video with paused=false
    // and readyState=1 until play() is called *after* data is buffered. Re-kick
    // playback whenever it has not actually started yet.
    if (video.paused || (video.currentTime === 0 && video.readyState < 2)) {
      video.play().catch(() => {});
    }
    if (video.readyState < 2) return;
    const ranges = video.buffered;
    const end = ranges.end(ranges.length - 1);
    const start = ranges.start(ranges.length - 1);
    if (end <= start) return;

    // Detect a genuine decode stall: playing with data ahead but currentTime stuck.
    if (userStarted && !document.hidden && video.readyState >= 2) {
      const now = performance.now();
      if (video.currentTime > lastProgressCt + 0.0005) {
        lastProgressCt = video.currentTime;
        lastProgressAt = now;
        stallAttempts = 0;
      } else if (end - video.currentTime > 0.2 && now - lastProgressAt > 1500) {
        lastProgressAt = now;
        stallAttempts++;
        if (stallAttempts === 1) {
          macLog('playback stalled with ' + (end - video.currentTime).toFixed(2) + ' s buffered; nudging', 'info');
          try { video.currentTime = Math.max(start, end - 0.04); } catch (_) {}
          video.play().catch(() => {});
        } else {
          macLog('playback stalled again; resetting MSE and requesting keyframe', 'error');
          resetMedia();
          createMediaSource();
          send({ type: 'sync' });
          return;
        }
      }
    }

    const lag = end - video.currentTime;
    const jumpToLive = () => {
      const target = Math.max(start, end - 0.04);
      try { video.currentTime = target; } catch (_) {}
      video.playbackRate = 1.0;
    };
    if (!caughtUp) {
      // Covers the primed start burst (~0.25 s) and a fresh resync: jump close to
      // live once so the next real screen change is shown within a frame.
      caughtUp = true;
      if (lag > 0.12) {
        jumpToLive();
        if (video.paused && !document.hidden) video.play().catch(() => {});
        return;
      }
    }
    if (lag > 0.75) {
      // Large drift (e.g. after a long static stretch or Wi-Fi hiccup): seek to live.
      jumpToLive();
    } else if (lag > 0.25) {
      video.playbackRate = 1.15;
    } else if (lag > 0.10) {
      video.playbackRate = 1.06;
    } else {
      video.playbackRate = 1.0;
    }
    if (video.paused && !document.hidden) video.play().catch(() => {});
  }

  // ───────────── Connection ─────────────

  function scheduleReconnect() {
    if (authFailed) return;
    if (document.hidden) { reconnectWhenVisible = true; return; }
    if (reconnectTimer) return;
    if (!userStarted && failedConnects >= 5) return; // passive prewarm gives up; tap retries
    failedConnects++;
    const delay = failedConnects <= 5 ? (userStarted ? 700 : 1000) : 2500;
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      if (!authFailed) connect();
    }, delay);
  }

  function connect() {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
    if (!TOKEN && CODE_REQUIRED) {
      if (!codeEntryMode) {
        showCodeEntry('SecondScreen',
                      'Enter the access code shown in the SecondScreen menu on your Mac.',
                      '', false);
      }
      return;
    }
    if (ws && (ws.readyState === WebSocket.CONNECTING || ws.readyState === WebSocket.OPEN)) return;

    const old = ws;
    if (old) {
      old.onopen = old.onmessage = old.onclose = old.onerror = null;
      try { old.close(); } catch (_) {}
    }

    const url = 'ws://' + location.hostname + ':' + WS_PORT + '/';
    let socket;
    try {
      socket = new WebSocket(url);
    } catch (e) {
      macLog('WebSocket creation failed: ' + e.message, 'error');
      scheduleReconnect();
      return;
    }
    ws = socket;
    socketPassive = !userStarted;
    socket.binaryType = 'arraybuffer';
    lastMessageAt = performance.now();

    socket.onopen = () => {
      if (socket !== ws) return;
      failedConnects = 0;
      lastMessageAt = performance.now();
      // Choose passive vs active at open time: if the user tapped while the socket
      // was still connecting, join as an active viewer right away.
      const passive = !userStarted;
      socketPassive = passive;
      fallbackRequested = false;
      const geometry = currentGeometry();
      joined = true;
      lastGeometryKey = geometry.width + 'x' + geometry.height + '@' + geometry.dpr;
      try {
        socket.send(JSON.stringify({
          type: 'join',
          code: TOKEN,
          passive: passive,
          width: window.innerWidth,
          height: window.innerHeight,
          dpr: window.devicePixelRatio || 1,
          geometry: geometry,
          ua: navigator.userAgent,
        }));
      } catch (e) {
        macLog('join send failed: ' + e.message, 'error');
      }
      if (!passive) lastStatsSentAt = 0;
    };

    socket.onmessage = (event) => {
      if (socket !== ws) return;
      lastMessageAt = performance.now();
      if (typeof event.data === 'string') {
        let msg = null;
        try { msg = JSON.parse(event.data); } catch (_) { return; }
        if (msg.type === 'hello') {
          document.title = msg.name || SCREEN_NAME;
          hostAutoCodec = !!msg.autoCodec;
          if (codecFallbackPending) {
            codecFallbackPending = false;
            fallbackRequested = false;
            if (!userStarted) {
              showOverlay('SecondScreen', 'Tap to connect to your Mac.', 'Tap to connect',
                          'On iPad: Share → Add to Home Screen for a chrome-free fullscreen.');
            }
          }
          if (TOKEN) saveCode(TOKEN);
        } else if (msg.type === 'error') {
          authFailed = true;
          socketPassive = false;
          userStarted = false;
          macLog('server error: ' + msg.message, 'error');
          const rejected = TOKEN;
          TOKEN = '';
          clearSavedCode(rejected);
          showCodeEntry('Access code required',
                        (msg.message || 'The Mac refused the connection.') +
                        '. Check the code in the SecondScreen menu on your Mac and try again.',
                        rejected, true);
          try { socket.close(); } catch (_) {}
        }
        return;
      }
      const bytes = new Uint8Array(event.data);
      if (bytes.length === 0) return;
      bytesInWindow += bytes.length;
      if (bytes[0] === 0x03) framesInWindow++;
      if (bytes[0] === 0x02) {
        handleInit(bytes);
      } else if (bytes[0] === 0x03) {
        handleFrame(bytes);
      }
    };

    socket.onclose = () => {
      if (socket !== ws) return;
      ws = null;
      joined = false;
      lastGeometryKey = '';
      clearTimeout(geometryReportTimer);
      socketPassive = false;
      const wasStarted = userStarted;
      resetMedia();
      if (authFailed) {
        authFailed = false;
        userStarted = false;
        return;
      }
      if (wasStarted) {
        showOverlay('Reconnecting…', 'Waiting for the Mac. Make sure SecondScreen is still running.', null, '');
        scheduleReconnect();
      } else {
        scheduleReconnect();
      }
    };

    socket.onerror = () => {
      try { socket.close(); } catch (_) {}
    };
  }

  function start() {
    if (userStarted) return;
    userStarted = true;
    authFailed = false;
    failedConnects = 0;
    reconnectWhenVisible = false;
    hideOverlay();
    video.muted = true;
    video.play().catch(() => {});
    if (ws) {
      if (ws.readyState === WebSocket.OPEN) {
        if (socketPassive) {
          socketPassive = false;
          send({ type: 'activate' });
        }
      } else if (ws.readyState === WebSocket.CONNECTING) {
        // onopen() will read userStarted and send an active join.
        socketPassive = false;
      } else {
        connect();
      }
    } else {
      connect();
    }
    showHud();
  }

  function submitCode() {
    const entered = (codeInput.value || '').trim();
    if (!entered) {
      try { codeInput.focus(); } catch (_) {}
      return;
    }
    TOKEN = entered;
    authFailed = false;
    codeEntryMode = false;
    userStarted = false;
    // Drop any old/stale socket before joining with the entered code.
    if (ws) {
      const old = ws;
      ws = null;
      old.onopen = old.onmessage = old.onclose = old.onerror = null;
      try { old.close(); } catch (_) {}
    }
    joined = false;
    lastGeometryKey = '';
    clearTimeout(geometryReportTimer);
    start();
  }

  // ───────────── UI events ─────────────

  codeForm.addEventListener('submit', (event) => {
    event.preventDefault();
    event.stopPropagation();
    if (codeEntryMode) submitCode(); else start();
  });

  // Explicit Enter/Go handling: some iOS keyboards only fire keydown for the Go key.
  codeInput.addEventListener('keydown', (event) => {
    if (event.key === 'Enter') {
      event.preventDefault();
      if (codeEntryMode) submitCode(); else start();
    }
  });

  video.addEventListener('click', () => {
    if (hudVisible) hideHud(); else showHud();
  });

  async function goFullscreen() {
    hideHud();
    try {
      if (typeof video.webkitEnterFullscreen === 'function') {
        video.webkitEnterFullscreen();
        return;
      }
    } catch (_) {}
    try {
      const el = document.documentElement;
      if (el.requestFullscreen) await el.requestFullscreen();
      else if (el.webkitRequestFullscreen) el.webkitRequestFullscreen();
      else macLog('fullscreen is not available; use Add to Home Screen');
    } catch (e) {
      macLog('fullscreen failed: ' + e.message, 'error');
    }
    showHud();
  }

  fsBtn.addEventListener('click', (event) => {
    event.stopPropagation();
    goFullscreen();
  });

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
      if (ws) { try { ws.close(); } catch (_) {} }
    } else {
      clearTimeout(reconnectTimer);
      reconnectTimer = null;
      if (reconnectWhenVisible || !ws || ws.readyState > WebSocket.OPEN) {
        reconnectWhenVisible = false;
        connect();
      }
      if (userStarted) video.play().catch(() => {});
    }
  });

  window.addEventListener('pageshow', () => {
    if (userStarted) video.play().catch(() => {});
    if (!ws || ws.readyState > WebSocket.OPEN) connect();
  });

  // Orientation/resize: screen panel dimensions change on rotation. Report the new
  // geometry (debounced); the host rebuilds the virtual display and the WebSocket
  // auto-reconnects with the new resolution. Toolbar-only resizes don't change
  // screen.width/height, so no message is sent.
  window.addEventListener('orientationchange', () => scheduleGeometryReport(350));
  window.addEventListener('resize', () => scheduleGeometryReport(450));
  if (screen.orientation && typeof screen.orientation.addEventListener === 'function') {
    screen.orientation.addEventListener('change', () => scheduleGeometryReport(350));
  }

  video.addEventListener('error', () => {
    if (video.error) macLog('video element error: code ' + video.error.code, 'error');
  });

  window.addEventListener('error', (event) => {
    macLog('page error: ' + event.message, 'error');
  });
  window.addEventListener('unhandledrejection', (event) => {
    macLog('unhandled rejection: ' + String(event.reason), 'error');
  });

  // ───────────── Timers (lightweight) ─────────────

  setInterval(tune, 100);

  setInterval(() => {
    const now = performance.now();
    const dt = (now - windowStart) / 1000;
    if (dt >= 1) {
      fps = framesInWindow / dt;
      mbps = bytesInWindow * 8 / dt / 1e6;
      framesInWindow = 0;
      bytesInWindow = 0;
      windowStart = now;
    }

    if (userStarted && ws && ws.readyState === WebSocket.OPEN) {
      if (now - lastMessageAt > 6000) {
        macLog('watchdog: no data for 6 s, reconnecting', 'error');
        lastMessageAt = now;
        try { ws.close(); } catch (_) {}
      }
      if (now - lastStatsSentAt >= 2000) {
        lastStatsSentAt = now;
        let lag = 0, buffered = 0;
        if (video.buffered.length) {
          const end = video.buffered.end(video.buffered.length - 1);
          const start = video.buffered.start(video.buffered.length - 1);
          lag = Math.max(0, end - video.currentTime);
          buffered = Math.max(0, end - start);
        }
        send({ type: 'stats', fps: fps, mbps: mbps, lag: lag, buffered: buffered });
      }
    }

    if (hudVisible) updateHudDom();
  }, 500);

  // Prewarm the stream while the start overlay is visible when we already have a
  // code (or the host has no access code). Opening the bare URL without ?k= shows
  // the access-code prompt first; ?autostart=1 (benchmarks/kiosk) skips the tap.
  codeInput.inputMode = NUMERIC_CODE ? 'numeric' : 'text';
  if (!TOKEN && CODE_REQUIRED) {
    connect(); // enters code-entry mode without opening a WebSocket
  } else if (AUTOSTART) {
    setTimeout(start, 0);
  } else {
    connect();
  }
})();
</script>
</body>
</html>
"""#
}
