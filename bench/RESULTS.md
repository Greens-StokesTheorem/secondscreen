# SecondScreen v2 optimization benchmark results

All numbers were measured on this MacBook Air M2 (macOS 15.1.1, 8 cores, 16 GB RAM)
against the same machine's original build (`bench/SecondScreen-baseline`, kept in
`bench/`) and the optimized build in `bench/results/v2-*.json`. Raw JSON files are in
`bench/results/`.

> CPU percentages are macOS `ps -o %cpu` (100% = one full CPU core). "Edge tree" is the
> sum of the headless Edge browser process and all its helper processes, measured by
> `bench/cpu-bench.mjs` via 0.5 s `ps` samples. Edge headless on `about:blank` costs
> ~9.6–12% by itself (median **11.3%**, with periodic internal spikes up to ~87% even
> on a blank page — see `v2-edge-floor.json`); medians are used to avoid those spikes.

## Summary (baseline → optimized)

| Metric | Baseline (v1) | Optimized (v2) | Improvement |
|---|---:|---:|---:|
| Launch → first captured frame, wall (median of 5 / 7) | 719.5 ms | **295.8 ms** | **2.43× faster** |
| Launch → first captured frame, wall (mean, incl. cold first runs) | 761.8 ms | **324.2 ms** | **2.35× faster** |
| HTTP/WS ports accepting connections (median) | 385.7 ms | **21.9 ms** | **17.6× faster** |
| Internal log: startup → first frame (median) | 706 ms | **282 ms** | **2.50× faster** |
| WebSocket join → init + keyframe (mean / median) | 76.5 / 78.1 ms | **2.26 / 2.29 ms** | **≈34× faster** |
| Browser tap → `playing` event (median) | 75.0 ms | **2.5 ms** | **30× faster** |
| Browser tap → first frame presented (median) | 89.1 ms | **24.1 ms** | **3.7× faster** |
| Browser tap → overlay hidden (median) | 0.8 ms | **0.3 ms** | 2.7× faster |
| Host CPU, idle (no viewer), mean | 0.43% | **0.00%** | ~0 (eliminated) |
| Host CPU, static screen streaming, mean | 6.37% | **0.00%** | **>100× lower** |
| Host CPU, active cursor motion, mean | 6.58% | **2.42%** | **2.7× lower** |
| Host CPU, active cursor motion, median | 7.4% | **2.6%** | **2.85× lower** |
| Client Edge tree CPU, static screen streaming, mean / median | 32.43% / 24.9% | **13.08% / 9.9%** | **2.5× lower** |
| Client Edge tree CPU, active cursor motion, median | 27.3% | 24.9% | ~same (decode-bound) |
| Host RSS, idle / static / active | 38.2 / 37.3 / 37.3 MB | **34.3 / 32.3 / 35.5 MB** | ~10% lower |
| Static stream traffic (10 s window) | ~4.5 Mb/s, 4.4–7.7 MB | **~0 (2–3 tiny frames = 0.00 MB)** + 410 KB burst on join | ~1000× lower steady-state |

Notes on how to read this:

- **Launch:** the baseline's first launch of each run included the cold outlier (924 ms);
  steady baseline launches were 698–757 ms, and steady v2 launches are 289–309 ms
  (first v2 run after rebuild was 482 ms vs baseline cold 924 ms). External wall timing
  is from `spawn()` in Node (includes ~15–20 ms spawn/log init); the internal log
  timeline isolates the app itself: encoder ready 199→184 ms, virtual display created
  306→113 ms, URLs printed 624→250 ms, capture started 690→269 ms, first captured frame
  706→282 ms (all medians). See `baseline-launch.json` / `v2-launch.json`.
- **Join latency:** baseline forced a fresh H.264 keyframe on every join (19.8–140.8 ms,
  often with 230–290 KB keyframes); v2 serves a cached primed anchor (below) so the
  join→keyframe time is just network + WebSocket scheduling (1.37–3.20 ms). See
  `baseline-ws.json` / `v2-ws.json`.
- **Tap latency:** measured in headless Edge via CDP (`bench/browser-click-bench.mjs`):
  load the page **without** autostart, let it settle, then click the real
  "Tap to connect" button. v1 baseline: overlay hidden median 0.8 ms, `playing` median
  75.0 ms, first frame presented median 89.1 ms (min 75.3). v2: overlay hidden median
  0.3 ms, `playing` event median 2.5 ms, first post-click frame presented 12.5/24.1/26.9 ms
  (median 24.1 ms). Before the tap, the v2 page already has the MSE SourceBuffer at
  `readyState 4` with 0.25 s buffered (in one of three runs the cached frame had
  already been presented behind the overlay). See `baseline-browser-click.json` /
  `v2-browser-click.json`.
- **Host CPU:** measured with `bench/cpu-bench.mjs` (0.5 s `ps` samples over 8–10 s).
  Idle = no clients. Static = headless Edge connected, playing a static desktop.
  Active = same client plus `bench/cursor-activity.swift`, which moves the cursor in
  a loop on the virtual display, generating ~41–60 fps of screen changes. Baseline
  active-cursor run encoded 598 frames in 10 s (60 fps, 4.7 Mb/s avg); v2 encoded
  412 frames (41.1 fps, 1.19 Mb/s avg) — 412 of 412 submitted, zero drops.
  See `baseline-cpu-*.json`, `v2-cpu-idle.json`, `v2-cpu-static.json`,
  `v2-cpu-active-cursor.json`.
- **Client CPU:** headless Edge baseline on `about:blank` has median 11.3% (steady
  samples 9.6–12.5%, plus periodic internal spikes up to 86.8%). With v1 streaming,
  Edge's tree sat at 20–28% during static streaming; with v2 it sits at 9.4–13%
  (median 9.9%), i.e. at the browser's idle floor — the stream-decode/composite
  cost dropped from roughly +14% to ~0%. During active 40 fps cursor motion Edge is
  still decode-bound at ~25% in both builds (active content is inherently video
  decoding; v2 sends 30% fewer frames and sustains it with zero drops).
- **Traffic:** old static streaming re-encoded/decoded the same frame at 60 fps
  (~4.5 Mb/s average). v2 sends 1 tiny heartbeat P-frame every 5 s in idle (0.00 MB
  in the 10 s server stat window), plus the 15-frame / ~410 KB primed anchor once per
  join. Text keepalive messages (every 2 s) keep the browser's 6 s watchdog alive.

## What changed

1. **Startup path reordering + overlap** (`main.swift`, `StreamPipeline.swift`):
   listeners start first (HTTP/WS ready in ~22 ms); VideoToolbox session creation runs
   asynchronously on the encode queue while `CGVirtualDisplay` is attached on the main
   thread; capture is launched before address probing; the 250 ms serial unreachable
   address probe became a parallel 80 ms probe behind the capture launch; the virtual
   display active poll went from 50 ms to 2 ms; UI (NSApplication/menu bar) is
   constructed only after capture launch.
2. **Primed warm anchor cache** (`StreamPipeline.swift`, `StreamHub.swift`): while no
   browser is active, the pipeline encodes a keyframe + 14 real P-frames (15 frames,
   ~0.25 s, ~410 KB) and caches `init + frames`. Every join/reconnect/idle transition
   re-anchors after the last viewer leaves; new clients receive the cached burst
   immediately at decode time 0. This solves Chromium/WebKit MSE startup buffering
   (Chromium would otherwise sit at `readyState 1` until ~0.2 s of media had been
   buffered), removes the per-join keyframe encode stall, and keeps the encoder's
   reference frame identical to the last cached frame so the next live P-frame is
   valid.
3. **Sparse idle streaming** (`StreamPipeline.swift`): output is event-driven, no
   longer 60 repeated frames/s. New captured frames are encoded immediately (paced to
   `--fps`); when the screen is static only a heartbeat P-frame goes out every 5 s.
   No timer runs with zero viewers; token-ordered outputs and a dedicated encode queue
   keep the state machine non-blocking, and stale live outputs are discarded across
   session boundaries.
4. **Encoder mode** (`VideoEncoder.swift`): standard hardware real-time rate control
   (no frame reordering, max delay 0, CABAC, High profile) instead of low-latency
   rate control. In testing, low-latency mode dropped forced keyframes after live
   frames under churn (delaying re-anchors by 300 ms–1 s); the real-time mode had zero
   dropped frames in the final run and stable ~2 ms joins. PTS uses a contiguous frame
   counter (not wall gaps) so sparse frames are never mistaken for elapsed time.
5. **Passive prewarm + activation protocol** (`WebPage.swift`, `StreamHub.swift`):
   the page opens the WebSocket on load and joins as `passive`; the server sends the
   cached init + primed frame burst without counting the page as a viewer or encoding
   live frames. Tapping hides the overlay immediately and sends `activate`; live frames
   start from the primed buffer. Loading a page does not start live encoding until the
   user actually connects.
6. **Client CPU reductions** (`WebPage.swift`): overlay and HUD use `display:none` when
   hidden (no lingering full-screen backdrop blur compositing); HUD DOM text is only
   updated while visible; playback is only started on tap/autostart (passive preload
   buffers the primed burst without playing); tune runs at 10 Hz and is a no-op until
   activated; MSE queue threshold raised to 80 for the primed burst; latency tuning
   tightens to jump above 180 ms to 40 ms behind live and run at 1.08× when 70 ms+
   behind; video playback is kicked reliably after MSE data arrives.
7. **Power assertions** (`PowerAssertion.swift`): while at least one active viewer is
   connected, the app holds `PreventUserIdleDisplaySleep` and
   `PreventUserIdleSystemSleep` assertions; they release when the last viewer leaves.
   This prevents macOS idle display sleep from tearing down ScreenCaptureKit capture
   (which otherwise froze the second screen mid-session).
8. **Menu bar/status integration**: active viewer count still updates from the server
   queue; passive pages don't count as connected devices; logs use the same path
   `/tmp/secondscreen.log`.

## Auto-fit / dynamic geometry (v2.1)

Auto-fit reports the tablet panel (`screen.width/height` + `devicePixelRatio`) from the
page and, when no active viewer is using the current geometry (or the sole active viewer
rotates), re-execs the host with a sanitized, aspect-preserving display geometry.
`bench/dynamic-geometry-test.mjs` drives headless Edge via CDP device-metrics emulation
against a test host on 18787/18788. On the build tested before the small-panel minimum
was raised, the 4 geometry steps in `bench/results/v2-dynamic-geometry.json` passed with
the same PID across all re-execs (8026) and zero page errors:

| Step | Reported panel | Host `/healthz` | Video | `/healthz` change | Page playing | Aspect error |
|---|---|---|---:|---:|---:|---:|
| Initial landscape | 1194×834 @2 | `ok 1194x834@2` | 2388×1668 | no restart | 115 ms (autostart) | 0% |
| Rotate portrait | 834×1194 @2 | `ok 834x1194@2` | 1668×2388 | 739 ms | 1303 ms | 0% |
| Arbitrary Retina panel | 1389×842 @2 | `ok 1308x792@2` | 2616×1584 | — | 1205 ms | 0.113% |
| 1× panel | 1920×1080 @1 | `ok 1920x1080@1` | 1920×1080 | — | 1456 ms | 0% |

The `1389×842@2` case is uniformly downscaled to 1308×792 logical (2616×1584 backing) by
the H.264 level-5.1 macroblock budget at 60 fps (16 384 MB/frame), preserving aspect to
within 0.11%. The large 1366×1024@2 panel at 60 fps sanitizes to 1176×882@2 (2352×1764
backing; `--fps 30` allows native 1366×1024@2). Testing tiny modes revealed WindowServer
does not reliably attach virtual display HiDPI modes at or below 480 pt on the short side
/ 800 pt on the long side (e.g. the real-tablet 480×1056@2 fell back to 960×2112 @1× and
stalled capture; 640×480, 720×480, 768×576 and 800×300 also failed; 800×600, 800×480,
640×800, 640×960, 640×1408@2, 640×1384@2, 640×854@2 and 852×640@1 work). The sanitizer
therefore upscales small panels uniformly to a short side ≥640 pt and long side ≥800 pt
(e.g. 320×240@1 → 852×640@1; 384×845 CSS @3.28× → 640×1408@2). Capture also accepts a
1× fallback whose logical dimensions equal the requested backing pixels, avoiding an
infinite size-mismatch retry if WindowServer rejects HiDPI. The extended 6-step auto-fit rerun
(including small and large panels) and `--no-auto-size` script run are pending because
they require live virtual-display churn and were paused while the Mac was in use.

Access-code entry is covered separately without any virtual display:
`bench/code-entry-test.mjs` serves the real `WebPage.swift` template from a mock
HTTP/WebSocket server and drives headless Edge through bare-URL prompt, wrong-code
error/retry, correct-code active join + save, saved-code auto-prewarm on the bare URL,
`?k=` passive prewarm + tap, stale `?k=` fallback, stale saved-code clearing,
alphanumeric code entry, `?autostart=1` not bypassing a missing code, and `--no-token`
skipping the prompt (`bench/results/v2-code-entry.json`, all 10 steps passed, zero page
errors).

The page-side half of auto-fit is likewise tested without a virtual display by
`bench/geometry-report-test.mjs` (same mock server + headless Edge/CDP): join carries
1194×834@2, unchanged resize events are ignored, rotation sends exactly one debounced
`geometry` message in ~360 ms, reconnect re-reports the rotated geometry, a DPR change
reports the new ratio on resize, `?gw=&gh=&gdpr=` overrides pin geometry across rotation,
an arbitrary 1389×842@2 panel reports its own geometry and rotates to 842×1389@2, a
partial override is ignored, and fixed-portrait raw `screen.width/height` reports in a
landscape viewport (and fixed-landscape reports in a portrait viewport) are normalized
to the actual orientation (`bench/results/v2-geometry-report.json`, all 11 steps
passed, zero page errors).

## Passive auto-fit restart storm fix (10wh-passive-autofit)

Two headless Edge pages joined in passive prewarm mode (no autostart) against a host
started on ports 19887/19888 with `--width 1194 --height 834 --scale 2 --auto-size
--no-arrange --no-cursor --access-code 123456`, `SECONDSCREEN_NO_UI=1`,
`SECONDSCREEN_VIRTUAL_SERIAL=18`: page A reported `1389×842@2` (sanitized to
`1308×792@2`) and page B reported `1920×1080@1`. The fix allows at most one
passive-triggered auto-fit per launch lineage, persisted across `execv` via the internal
`--passive-auto-fit-used` flag; active join/activate requests are never gated. The 10 s
storm window started after page B joined (and page A had reconnected/prewarmed).
Baseline is `main` (`153a124`) built in `/Users/autumn/secondscreen`; fixed is this
branch. Raw JSON: `bench/results/10wh-passive-autofit-before.json` and
`bench/results/10wh-passive-autofit-after.json`.

| Metric (10 s storm, two idle passive pages) | Baseline (main) | Fixed (`10wh-passive-autofit`) |
|---|---:|---:|
| Starts before page A / after first passive fit | 1 → 2 | 1 → 2 (272 ms) |
| Extra `SecondScreen starting` during storm | +10 (12 total) | **0 (2 total)** |
| `/healthz` changes during storm | 16 (ping-pong `1308x792@2` ↔ `1920x1080@1`, incl. transient nulls) | **0** (`ok 1308x792@2` throughout) |
| Auto-fit reconfigurations during storm | 10 | **0** |
| Ignored passive auto-fit log lines during storm | 0 | 1 (page B suppressed; still prewarmed in 277 ms) |
| Tap page B after passive budget spent | not measured (`--baseline` skips active steps) | refit to `ok 1920x1080@1` in 846 ms, starts 2→3 |
| Third active client (`1024×768@2`) | not measured | refit to `ok 1024x768@2` in 1005 ms, starts 3→4 |
| PID preserved across refits / page errors / cleanup | yes (`68943`) / 0 / clean | yes (`69160`) / 0 / clean |

Both runs returned `ok: true` (baseline mode expects churn; fixed mode asserts stability
and active-path refits). `scripts/test-config.sh` passes 266/266 pure-logic checks,
including passive-budget parsing, restart-arg propagation and coordinator gating.

Reproduce (no other SecondScreen running; creates one virtual display on serial 18;
cleans up host/Edge processes):

```bash
cd /Users/autumn/.local/share/opencode/worktree/818e8e/10wh-passive-autofit
swift build -c release
# Baseline from main (pre-fix) in baseline mode:
node bench/passive-autofit-storm-test.mjs \
  /Users/autumn/secondscreen/.build/release/SecondScreen \
  bench/results/10wh-passive-autofit-before.json \
  /tmp/10wh-passive-before.log --baseline
# Fixed build (asserts <=2 total starts, stable health, active refits):
node bench/passive-autofit-storm-test.mjs \
  .build/release/SecondScreen \
  bench/results/10wh-passive-autofit-after.json \
  /tmp/10wh-passive-after.log
```

## Access persistence + orientation normalization (v1.2.2)

- **Mac side:** a default (non-explicit) access code is generated once and saved to
  `~/Library/Application Support/SecondScreen/access-code.txt` (mode 0600) instead of
  changing every launch; `--access-code` remains a per-launch override, `--no-token`
  disables auth. `AccessCodeStore` trims/validates the file and replaces invalid content.
- **Browser side:** accepted codes are stored in `localStorage`
  (`secondscreen.accessCode`) and reused on the next visit; opening the bare URL then
  goes straight to passive prewarm + **Tap to connect**. Auth errors clear only the
  rejected code, prefill/select it in the prompt, and hide the HUD.
- **iPad orientation:** `currentGeometry()` uses `screen.orientation` (fallback: visible
  viewport orientation) to decide whether to orient the panel's long/short sides as
  landscape or portrait. Some iPad configurations report `screen.width/height` in fixed
  portrait order even when held landscape; this prevented the host from permanently
  fitting the virtual display as vertical. Verified in both mismatch directions via CDP
  emulation in `geometry-report-test.mjs` (no virtual display). The real reported case
  (raw `970x1389@2` in a landscape viewport) sanitizes to 1224×856@2 at 60 fps
  (1388×970@2 at 30 fps) and is covered in `test-config.swift`.

## Host responsiveness tuning (v1.2.1)

A real iPad session log (12:23–12:27) showed continuous small screen changes (~18 fps of
small P-frames, ~0.47 Mb/s) where the encoder's periodic 2-second keyframes accounted for
more than half the traffic as ~330 KB bursts. Changes for host/main-screen responsiveness:

- **No periodic keyframes (v1.2.1 experiment, reverted in v1.2.3):**
  `MaxKeyFrameInterval`/`Duration` were briefly a 10-minute safety net; v1.2.3 restored
  2 s timeline keyframes because iPad Safari MSE stalls/freezes when long-GOP streams
  have no recent random-access frame for seeks/eviction (see below).
- **Priority:** capture, pipeline, encode, and server queues run at `userInitiated`
  instead of `userInteractive`, so video work yields to WindowServer/UI.
- **Opaque capture:** `SCStreamConfiguration.shouldBeOpaque = true` for display frames.
- **Client stat fix:** `framesInWindow` is incremented for media frames again, so the HUD
  and `stats` messages report real fps instead of always 0.

Quick single-display profile from a clean test host (headless WS viewer, no decode):
host app CPU 0.4–3.7% (of one core), and during 3.5 s of cursor motion on the virtual
display the client received 172 frames / 550 KB with exactly **1 keyframe** (the warm
anchor), versus 3 keyframes / 1.49 MB in the equivalent pre-change run. That
no-periodic-keyframe configuration later showed random stream freezes on the real iPad
and was reverted in v1.2.3. WindowServer measurements were noisy because `mds_stores`
(Spotlight) was pegging ~100% of a core on this Mac throughout; in the 30 Hz run
(`--fps 30`) WindowServer during cursor motion was median ~24% versus ~40% at 60 Hz, so
`--fps 30` remains the recommendation on a loaded Mac. Full benchmark tables above were
not rerun to avoid live virtual-display churn.

## Safari playback reliability (v1.2.3)

Real-session logs from the v1.2.2 build (iPad at 192.168.1.51, 1224×856 @2) showed
healthy host capture/encoding and TCP delivery with zero server drops, yet the client
would periodically reload/reconnect after stalling; `[pipeline]` showed `keyframes=0`
for minutes of continuous ~57 fps streaming after the warm anchor. Two likely causes
were addressed:

1. **Periodic keyframes restored:** `MaxKeyFrameInterval = fps*2` and
   `MaxKeyFrameIntervalDuration = 2` (encoded-frame timeline). Long-GOP streams have no
   random-access frame once the warm anchor ages out of Safari's MSE buffer, so buffer
   eviction or latency seeking can stall until a fresh keyframe; in sparse idle streams
   frame-count time barely advances so the cost stays near zero, while continuous
   motion gets a keyframe about every 2 s.
2. **Less aggressive seeking + stall recovery (`WebPage.swift`):** tune now does one
   hard catch-up to `end - 40 ms` per media session (anchor/resync), then uses gentle
   1.06×/1.15× playbackRate catch-up and only seeks on >750 ms drift. If `currentTime`
   stops advancing for ~1.5 s while >0.2 s of future data is buffered, the page nudges
   playback once, then resets MSE and sends `sync` so the host forces a keyframe
   (`browser [...]` log lines expose this if it happens). Mock tests validate page
   loading/syntax and protocol behavior but do not decode video; a live iPad check is
   needed to confirm the freezes are gone.

## Fresh v1.2.3 re-run (2026-12-25 ~17:00, loaded Mac)

Re-ran the same harness against the current v1.2.3 build after auto-fit/orientation,
saved access codes, QoS/opaque capture, restored 2 s keyframes and stall recovery.
The original v1/v2 columns above came from an idle Mac; **this run happened while
`mds_stores` (Spotlight) was pegged at ~92–100% of a core and WindowServer sat at
23–30% with SecondScreen off** (load average ~2.8–4.7). Re-running the old baseline
binary under the same load took **1,679.4 ms** median launch → first frame (2.3× its
original 719.5 ms), confirming the machine itself was much busier. Raw files:
`bench/results/v1.2.3-*.json`.

| Metric | v1 baseline (original) | v2 pass (original) | v1.2.3 now (loaded) |
|---|---:|---:|---:|
| Launch → first frame, wall (median) | 719.5 ms | 295.8 ms | **961.2 ms** (mean 1,150.4) |
| └ same baseline binary re-run now | — | — | **1,679.4 ms** median (1.75× slower than v1.2.3) |
| Ports ready, `/healthz` (median) | 385.7 ms | 21.9 ms | **33.0 ms** (WS TCP 34.7; baseline re-run now 1,039.9) |
| WS join → init+keyframe (median / mean) | 78.1 / 76.5 ms | 2.3 / 2.26 ms | **2.05 / 2.33 ms** |
| Tap → playing (median) | 75.0 ms | 2.5 ms | **2.6 ms** (mean 6.8; one 17.2 ms outlier) |
| Tap → first presented frame (median / mean) | 89.1 / — ms | 24.1 / 21.2 ms | **23.4 / 20.0 ms** (anchor preloaded 2/3 runs vs 1/3) |
| Host CPU idle, mean % of one core | 0.43% | 0.00% | **0.02%** (median 0; one 0.3 sample) |
| Host CPU static streaming, mean | 6.37% | 0.00% | **0.03%** (median 0) |
| Host CPU active cursor, mean / median | 6.58% / 7.4% | 2.42% / 2.6% | **3.18% / 3.4%** (min 1.5, max 4.2) |
| Client Edge tree static CPU, median / mean | 24.9% / 32.43% | 9.9% / 13.08% | **12.3% / 17.78%** (Edge floor now 13.0% / 16.58%) |
| Host RSS idle / static / active (MB) | 38.2 / 37.3 / 37.3 | 34.3 / 32.3 / 35.5 | **32.7 / 28.1 / 32.7** |
| Static stream traffic, 10 s window | ~4.5 Mb/s | ~0 (2–3 tiny frames) | **2 frames / 0.00 MB** + 405.7 KB anchor per join |
| Active motion encoded / 10 s | 598 frames, 4.70 Mb/s | 412 frames, 1.19 Mb/s | **426 frames, 1.20 Mb/s** (42.6 fps, 3 keyframes, 0 drops) |
| Sparse idle → new buffered media | — | 688 ms | **616 ms** (idle stats latency 57 → 40 ms) |
| Tap → overlay hidden (median) | 0.8 ms | 0.3 ms | **0.6 ms** |

Takeaways: non-launch latency and steady-state CPU/bandwidth still match v2 within
noise (WS join 2.05 ms, tap → first frame 23.4 ms, host static 0.03%, active motion
1.20 Mb/s, zero drops). Launch and port timings are dominated by the current system
load (old baseline went from 719.5 to 1,679.4 ms; v1.2.3 beats that re-run 1.75× for
first frame and ~31× for ports). Restored 2 s keyframes added no measurable static
bandwidth (0.00 MB window) or active-motion regression (1.20 vs 1.19 Mb/s). Client
static/active CPU now tracks the raised headless Edge idle floor (13.0% vs 11.3%
median); the client remains decode-bound during motion.

## Low-impact / adaptive fps + stream resolution scale (v1.3.0, next steps)

Implemented in the working tree after v1.2.3 (built + unit-tested; no virtual display
was launched for these steps):

- `RuntimeConditions` + `Config.resolveFps` resolve effective fps to
  `min(requested, 30)` under manual `--low-impact` or (unless
  `--no-auto-low-impact`) Low Power Mode / serious-or-critical thermal pressure.
  `--fps` is now the requested maximum; `fpsCapReason` records why it was capped.
- Effective fps drives geometry sanitization. Config keeps canonical source geometry
  (`sourcePointWidth/Height/Scale`) and re-sanitizes on fps changes: 1388×970 @2 fits
  at 30 fps vs 1224×856 @2 at 60 fps; restart args pass requested fps + source
  geometry so re-exec re-applies the current conditions cleanly.
- Menu bar adds **Low-impact mode (30 fps max)** checkbox; toggling or a runtime
  Low Power/thermal notification calls the shared clean re-exec path only when fps or
  geometry actually changes, preserving auto-fit, access code, ports and flags.
- **Stream resolution scale (`--stream-scale 0.25–1.0`, default 1.0):** capture,
  encoder and fMP4 muxer use even-rounded stream pixels rather than the display backing
  pixels (`0.5` = 1x dimensions from a 2x display, 4× fewer pixels; `0.75` = 1.5x).
  Target bitrate scales by pixel area (min 1 Mb/s): 16 Mb/s → 4 Mb/s at 0.5, 9 Mb/s at
  0.75. Geometry sanitizing checks the display backing ≤4096 px but evaluates the
  H.264 level-5.1 macroblock budget on stream pixels, so 1366×1024@2 and 1920×1080@2
  stay native at 60 fps with a 0.5 stream. Capture sets `scalesToFit = true` and
  `preservesAspectRatio = false` for the <0.1% even-pixel rounding; `hello` reports
  stream dimensions; auto-fit, low-impact re-resolution, restart args and menu summary
  preserve/show the scale (WindowServer still composites the full display; the win is
  capture/encode/network/client decode, so pair with `--low-impact` for compositor
  load).
- `scripts/test-config.sh`: **240/240 checks pass** (54 new checks across both steps:
  Low Power/thermal/manual fps combinations, fps 24/30/120, geometry
  expansion/contraction, runtime refresh/toggle semantics, restart args, stream
  dimensions/rounding/clamping, bitrate scaling, stream-budget sanitizer cases and an
  invariant sweep). Release build links cleanly; page mock tests remain 10/10 and
  11/11 and codec fallback 2/2. The single-display live runtime/fallback session
  (below) subsequently passed all steps.

## Codec evaluation: HEVC with H.264 fallback (v1.3.1)

Default remains H.264 for compatibility. `--codec auto` starts HEVC hardware
(`hvc1`/`hvcC`, Main AutoLevel) and falls back to H.264 in the same launch if the page
rejects the init codec; `--codec hevc` forces HEVC. `hello` carries `codec` and
`autoCodec`; WebPage sends `{"type":"fallback","codec":"h264"}`, shows **Switching
codec…**, and after the host re-exec restores **Tap to connect**. The fallback choice
propagates through later auto-fit/low-impact restarts.

**Synthetic before/after (`bench/codec-bench.swift` → `bench/results/codec-bench.json`,
real VideoEncoder + FMP4Muxer, moving screen-like frames, no display, all frames
delivered, no drops):**

| Scenario | H.264 | HEVC | Note |
|---|---:|---:|---|
| 2388×1668 @60, 2 s high motion, target 16 Mb/s | 12.1–13.8 Mb/s | **7.9–10.3 Mb/s** | HEVC ~18–35% lower bitrate |
| 1194×834 @60, 3 s mostly flat, target 4 Mb/s | 0.19 Mb/s | 0.48–0.54 Mb/s | H.264 smaller on simple low-res |
| 1194×834 @30, 3 s mostly flat, target 4 Mb/s | 0.18–0.21 Mb/s | 0.35–0.56 Mb/s | H.264 smaller on simple low-res |

Codec strings produced: `avc1.640033` (2x H.264), `avc1.640028`/`avc1.640020` (1x
H.264), `hvc1.1.6.L150.B0` (2x HEVC), `hvc1.1.6.L120.B0` (1x HEVC). AVFoundation
(`scripts/validate.swift`) decoded the muxed files: 1194×834 HEVC 180 frames / 3 s,
2388×1668 HEVC 120 frames / 2 s, H.264 180 frames; all `isPlayable=true`,
`reader status=2 (completed)`. System WebKit `MediaSource.isTypeSupported` returned
true for `hvc1.1.6.L120.B0` and `hvc1.1.6.L150.B0`. An offscreen WKWebView MSE playback
probe could not open MediaSource in the harness even for H.264, so WebKit playback still
needs a live check. A brief live host smoke with `--codec auto --low-impact
--stream-scale 0.5` validated the HEVC path in headless Edge end-to-end: HEVC hardware
encoder 1194×834 @30Hz target 4 Mb/s, display 2388×1668 @30Hz, 0.5× capture, page init
`codec=hvc1.1.6.L120.B0`, MediaSource open, video 1194×834 `readyState=4`, playing
(17 fps, 0.4 Mb/s, 36 ms HUD). The test virtual display was cleaned up afterward; only
the main display remained. iPad HEVC playback remains unverified (fallback covers MSE
rejecting HEVC at init/addSourceBuffer).

**Tests:** `scripts/test-config.sh` **249/249** (codec policy + RFC 6381 strings);
`bench/codec-fallback-test.mjs` 2/2 (auto fallback message + overlay switching/restore
on reconnect; non-auto shows Cannot play video and sends no fallback); code-entry
10/10; geometry 11/11. Live brief check of low-impact + stream scale logged 30 fps
cap/low-impact, encoder 1194×834@30Hz target 4 Mb/s, display 2388×1668@30Hz, capture
1194×834@30Hz 0.5×, warm anchor 8 frames/91 KB, and Edge decoded 1194×834 playing.

### Controlled live runtime + HEVC fallback session

`bench/runtime-toggle-test.mjs` (one test host on alternate ports 18787/18788, ONE
virtual display written to /tmp, cleaned up in `finally`; result JSON
`bench/results/v1.3.1-runtime-live.json`, PID 94220 alive throughout, 6 log starts =
5 reconfigurations, final health `ok 1194x834@2`):

| Step | Trigger | Observed (same PID 94220) |
|---|---|---|
| Initial | conditions nominal, `--codec auto --stream-scale 0.5` | HEVC 1194×834 @60Hz, target 4 Mb/s; display 2388×1668 @60Hz; capture stream 0.5× (1194×834) |
| Manual low-impact ON | SIGUSR1 (same handler as menu-bar toggle) | 929 ms → log `low-impact cap: 30 fps (requested 60) — low-impact mode`; HEVC @30Hz; display @30Hz (new id 197) |
| Manual low-impact OFF | SIGUSR1 | 1000 ms → HEVC @60Hz, display @60Hz (id 198), no cap log |
| Low Power Mode ON | conditions file `lowPower` + SIGUSR2 | 877 ms → cap log `Low Power Mode`; HEVC @30Hz, display @30Hz (id 199) |
| Thermal while capped | conditions file `thermalHot` + SIGUSR2 | 51 ms → `adaptive conditions: 30 fps (thermal pressure)`, **no restart** (start count unchanged) |
| Nominal restored | conditions file `nominal` + SIGUSR2 | 1014 ms → HEVC @60Hz, display @60Hz (id 200) |
| Live HEVC→H.264 fallback | Edge smoke `?autostart=1&nohevc=1` URL | host `cannot decode HEVC; falling back to H.264` → `switching to H.264` → re-exec H.264 1194×834 @60Hz; page console `init: codec=avc1.640028`, MediaSource open; INFO `readyState:4, videoWidth:1194, videoHeight:834, overlayHidden:true, error:null`, HUD `17 fps · 0.0 Mb/s`; host `client active` + browser stats |

Test-only hooks used only by this harness: `SECONDSCREEN_TEST_HOOKS=1` (SIGUSR1
invokes the low-impact toggle handler, SIGUSR2 the condition-change handler),
`SECONDSCREEN_TEST_CONDITIONS_FILE` (overrides RuntimeConditions.current), and
`?nohevc=1` (page rejects HEVC init). After cleanup only the built-in display remained
active and no SecondScreen/test/Edge processes were left. Real iPad HEVC playback
remains the only unverified target because it needs the physical tablet.

## In-process same-geometry fps updates (v1.3.2 / 10wh-inprocess-fps)

**Baseline (v1.3.1, `bench/results/v1.3.1-runtime-live.json`):** every effective fps
change at the same `1194×834@2` geometry re-executed the whole process. Manual
low-impact ON took **929 ms**, OFF **1000 ms**, Low Power ON **877 ms**, nominal
restore **1014 ms**; each transition created a new virtual display ID (197→198→199→200)
and disconnected/reconnected the browser (6 log starts / 5 reconfigurations in the
session).

**After (`bench/results/10wh-inprocess-fps-after.json`,
`10wh-inprocess-fps-runtime.json`):** same-geometry transitions stay in one process/
display ID with zero client reconnect. Main-thread state/logs (`frame rate updated
in-process`, pipeline pacing/muxer, server `hello`, menu, encoder update queued on the
encode queue) update immediately; a coalesced background worker updates the
ScreenCaptureKit stream interval first and then re-applies the virtual-display refresh
off-main (with up to 2 s display-mode polling). Display refresh never blocks main and
never triggers re-exec on failure.

| Same-geometry transition | v1.3.1 re-exec baseline (signal→new stream) | v1.3.2 immediate stream path (signal→logs / `hello`) | v1.3.2 async capture+display completion |
|---|---:|---:|---:|
| Manual low-impact ON (60→30) | 929 ms, new display id | **7 ms** / 8 ms (`runtime-toggle`: 15 ms) | **129 ms** (capture log 31 ms, display apply 99 ms); `runtime-toggle`: 305 ms |
| Manual low-impact OFF (30→60) | 1000 ms, new display id | **8 ms** / 9 ms (`runtime-toggle`: 7 ms) | **296 ms** (capture log 41 ms, display apply 247 ms); `runtime-toggle`: 365 ms |
| Low Power Mode ON (60→30) | 877 ms, new display id | **30 ms** / 41 ms (`runtime-toggle`: 89 ms) | **211 ms** (capture log 54 ms, display apply 148 ms); `runtime-toggle`: 371 ms |
| Thermal reason change while capped | 51 ms, no restart | **8 ms**, reason-only (no rate/display change) | — |
| Nominal restored (30→60) | 1014 ms, new display id | **62 ms** / 70 ms (`runtime-toggle`: 15 ms) | **279 ms** (capture log 48 ms, display apply 213 ms); `runtime-toggle`: 126 ms |
| Rapid 60→30→60 toggle | not supported in place (2 re-execs) | **38 ms** then **24 ms** / `hello` 33 ms | **248 ms** to settled 60Hz: only 1 coalesced display refresh (@60Hz), 2 capture updates (30 then 60) |
| Geometry change: 1366×1024@2 low-impact ON/OFF | re-exec expected | immediate handler then re-exec **1303 / 1453 ms** | starts 1→2→3, display ids 302→303→304, 1176×882@60 ↔ 1366×1024@30; final health `ok 1176x882@2` |

Notes: `inprocess-fps-test.mjs` measures from `kill()` to the complete marker set
(5 ms polling); log timestamps show the main handler/pipeline/`hello` lines landing in
the same millisecond or ~1–2 ms later, with the encoder update queued within ~2–48 ms
under the current machine load (load average ~5). The slower ~100–320 ms portion is
`CGVirtualDisplay.applySettings` itself, moved off main and verified by polling
`CGDisplayCopyDisplayMode`; capture `SCStream.updateConfiguration` is serialized before
it and completes in ~30–60 ms. `runtime-toggle-test.mjs` still covers HEVC→H.264
fallback: finalStarts 2 (codec change still re-execs once), final health
`ok 1194x834@2`, all same-geometry steps stay at starts=1.

**Active viewer browser continuity + slow network + old device**
(`bench/results/10wh-inprocess-fps-continuity.json`, copied test
`bench/fps-continuity-browser.mjs`): one headless Edge H.264 `1194×834` viewer stayed
playing across 6 toggles (motion 60↔30, CDP 1.5 Mb/s + 120 ms RTT, 6× CPU throttling):
`updateMs` 140/165, 131/231, 102/161 ms (script waits for both immediate and async
logs); every toggle had frames + currentTime advancing, `wsCreated=1`, `wsClosed=0`,
`clientLeftLines=0`, `reexecs=0`, zero page errors, final starts 1, one display id
(307), pid alive. `readyState` stayed 2–4 and never paused; buffered time grew.

## Verification checks run after the changes

- `swift scripts/validate.swift` on a recorded live capture: AVFoundation reports
  `isPlayable=true`, 2388×1668, 60 fps, all frames decode cleanly (e.g. 716 frames
  over 12 s, 0..11.917 s).
- `node bench/legacy-client-test.mjs` (`v2-legacy.txt`): the **old v1 browser page**
  served from the baseline binary still plays against the new server (readyState 2+,
  hidden overlay, time advances during active cursor motion, zero console errors).
  This preserves automatic reconnect for an already-open iPad tab.
- Safari (WebKit, macOS) autostart test with the new primed stream: video renders
  (screenshot) and browser stats report `lag 0 ms, buffered 0.27 s`; cursor activity
  delivers live frames (server `frames_sent` grew from 1 to 63).
- `node bench/browser-resume.mjs` (`v2-resume.txt`): idle static stream sits at
  `ct 0.227 s / buffered 0.283 s` with no growth; moving the cursor resumes frames and
  time advances again.
- Auth & code entry: HTTP `/` serves the viewer page without `?k=` (the page asks for
  the code); WebSocket bad-code still returns "Invalid access code" and closes;
  `bench/code-entry-test.mjs` passes all 10 checks (including saved code auto-prewarm
  and stale saved-code clearing) with zero page errors.
- Geometry reporting: `bench/geometry-report-test.mjs` passes all 11 CDP emulation checks
  (join geometry, resize dedupe, one debounced rotation message, reconnect re-report,
  DPR change, pinned overrides, arbitrary panel rotation, partial override ignored, and
  raw portrait/landscape screen-order mismatches in both directions) with zero page
  errors.
- Config/sanitizer/persistence/adaptive-fps/stream-scale/codec: `scripts/test-config.sh`
  passes all 249 pure-logic checks (no app launch/display) covering flags, restart args,
  ports, access codes, sanitizer device cases (including 1366×1024@2 @60 → 1176×882@2
  full stream vs native at 0.5 stream, 1920×1080@2 native at 0.5 stream, 390×844@2 →
  640×1384@2, real tablet 384×845@3.28× → 640×1408×2, small-panel floor 320×240@1 → 852×640@1), an invariant sweep (even dims,
  side ≤4096, H.264 level-5.1 macroblock budget, aspect <1%), `fromClient` validation,
  `AccessCodeStore` save/reuse/trim/invalid-replace/0600/write-failure behavior,
  low-impact/Low Power/thermal fps capping, geometry re-sanitization, restart args,
  stream-scale dimensions/bitrate/budget, and codec policy/RFC 6381 codec strings.
- Power assertions: verified via `pmset -g assertions` while a viewer is connected.

## How to reproduce

```bash
cd ~/secondscreen
swift build -c release

# 0. Config/sanitizer pure-logic tests (no app launch / no virtual display)
scripts/test-config.sh

# 1. Launch timing (no other SecondScreen running; uses ports 18787/18788)
node bench/launch-bench.mjs .build/release/SecondScreen 7 --json bench/results/v2-launch.json

# 2. Start a headless host for the remaining tests (code 123456, ports 8787/8788)
SECONDSCREEN_NO_UI=1 .build/release/SecondScreen --access-code 123456 &

# 3. WebSocket join latency
node bench/ws-bench.mjs 127.0.0.1 8788 123456 8 --json bench/results/v2-ws.json

# 4. Tap → playback/first-frame latency in headless Edge
#    (gw/gh/gdpr pin the 1194×834@2 benchmark geometry so auto-fit does not refit Edge)
node bench/browser-click-bench.mjs 'http://127.0.0.1:8787/?k=123456&gw=1194&gh=834&gdpr=2' 3 \
  --json bench/results/v2-browser-click.json

# 5. CPU: idle, static streaming, active cursor streaming
node bench/cpu-bench.mjs idle <host-pid> 8 --json bench/results/v2-cpu-idle.json
node bench/cpu-bench.mjs static <host-pid> 10 --json bench/results/v2-cpu-static.json
( swift bench/cursor-activity.swift 17 & )
node bench/cpu-bench.mjs static <host-pid> 10 --json bench/results/v2-cpu-active-cursor.json
node bench/edge-floor.mjs    # headless Edge idle floor for context

# 6. Sparse idle → motion resume, legacy page compatibility
node bench/browser-resume.mjs 'http://127.0.0.1:8787/?k=123456&autostart=1&gw=1194&gh=834&gdpr=2'
node bench/legacy-client-test.mjs

# 7. In-page access-code entry + geometry reporting (mock server + headless Edge; no
#    virtual display needed)
node bench/code-entry-test.mjs bench/results/v2-code-entry.json
node bench/geometry-report-test.mjs bench/results/v2-geometry-report.json
node bench/codec-fallback-test.mjs bench/results/v2-codec-fallback.json
node bench/runtime-toggle-test.mjs .build/release/SecondScreen bench/results/10wh-inprocess-fps-runtime.json
node bench/inprocess-fps-test.mjs .build/release/SecondScreen bench/results/10wh-inprocess-fps-after.json
node bench/fps-continuity-browser.mjs .build/release/SecondScreen bench/results/10wh-inprocess-fps-continuity.json
swiftc -parse-as-library -O Sources/SecondScreen/VideoCodec.swift Sources/SecondScreen/VideoEncoder.swift Sources/SecondScreen/FMP4Muxer.swift Sources/SecondScreen/Log.swift bench/codec-bench.swift -o /tmp/codec-bench && /tmp/codec-bench --json bench/results/codec-bench.json

# 8. Dynamic auto-fit / --no-auto-size (test host on 18787/18788; creates virtual displays)
SECONDSCREEN_NO_UI=1 SECONDSCREEN_LOG=/tmp/geom-test.log SECONDSCREEN_VIRTUAL_SERIAL=17 \
  .build/release/SecondScreen --access-code 123456 --http-port 18787 --ws-port 18788 \
  --name GeomTest --no-arrange &
sleep 2.5
node bench/dynamic-geometry-test.mjs http://127.0.0.1:18787 123456 bench/results/v2-dynamic-geometry.json
pkill -f 'name GeomTest'
SECONDSCREEN_NO_UI=1 SECONDSCREEN_LOG=/tmp/noauto-test.log SECONDSCREEN_VIRTUAL_SERIAL=17 \
  .build/release/SecondScreen --access-code 123456 --http-port 18787 --ws-port 18788 \
  --name GeomTest --no-arrange --no-auto-size --width 1194 --height 834 --scale 2 &
sleep 2.5
node bench/no-auto-size-test.mjs http://127.0.0.1:18787 123456 bench/results/v2-dynamic-no-auto.json /tmp/noauto-test.log
pkill -f 'name GeomTest'
```

`bench/SecondScreen-baseline` is the pre-optimization binary used for the baseline
column; the baseline JSON and the real-iPad session log/CPU sample from the old build
are in `bench/results/live-baseline-*` and `baseline-*.json`.

## Live-stream join anchor burst (`10wh-live-join-anchor`)

Measured 2026-12-26 on the same MacBook Air M2 (macOS 15.1.1, 8 cores, 16 GB RAM).
Before = main baseline binary `/Users/autumn/secondscreen/.build/release/SecondScreen`
(unfixed); after = worktree `.build/release/SecondScreen`. Each scenario starts a
fresh headless host on ports 19787/19788 with a unique log/profile/virtual display and
cleans up in `finally`. Raw JSON:
`bench/results/10wh-live-join-before.json` /
`bench/results/10wh-live-join-after.json`; earlier baseline captures are preserved as
`10wh-live-join-baseline-{browser-static,browser-motion,raw}.json`; regression checks are
in `10wh-live-join-regressions.json`.

| Condition (second viewer joins an already-active stream unless noted) | Before | After |
|---|---|---|
| Static screen, raw viewer A active → Edge B join (9 s timeout) | **Timed out**: 0 frames presented, readyState 1, buffered `[0, 0.05] s`, stats `idle · 0.0 Mb/s · 17 ms` | **101.0 ms** to first `requestVideoFrameCallback`, 4 presented frames, readyState 1, buffered `[0, 0.2667] s`, 0 errors |
| Static, raw A active → raw B join (frames in 1.5 s) | 1 frame: key at 14.31 ms (14.31 ms last) | **16 frames** (1 key + 15 P) by 3.03 ms (key 2.68 ms) |
| Forced-key burst path: raw A + cursor motion invalidates live burst, static, raw B joins | 1 frame: key at 15.25 ms | **15 frames** (1 key + 14 P): key 16.15 ms, last P 164.18 ms |
| Forced-key burst path + Chromium MSE: Edge B joins after motion+static (9 s timeout) | **Timed out**: 0 frames, buffered `[0, 0.0333] s` | **138.0 ms** to first presented frame, buffered `[0, 0.25] s` (accepts live-timeline burst) |
| Motion: raw A active + cursor moving, Edge B joins | 302.2 ms | **154.2 ms** (no regression) |
| Motion regression: Edge A already playing, Edge B joins + motion | A +75 frames / +1.3167 s media; B 303.0 ms; 0 errors | A +82 frames / +1.55 s media; B **132.8 ms**; 0 page errors/bad logs |
| Dropped connection overlap: raw A stops all traffic without closing; Edge B joins ~6.3 s after silence while A still active (9 s timeout) | B **timed out** (0 frames, buffered `[0, 0.0333] s`); old A dropped at 9082.9 ms; reconnect at 6295.1 ms after silence | B **104.9 ms**, buffered `[0, 0.2833] s`; reconnect at 6313.7 ms while A still open; old A dropped at 9045.6 ms; after removal B played 52 more frames / +1.1167 s media in a 1.2 s motion pulse, 0 errors |
| Many viewers: 20 active raw clients + Edge B joining static screen | Edge B **timed out** (0 frames, buffered `[0, 0.0333] s`); raw clients not all primed (`rawAllOk:false`, repeated keyframes); host CPU mean 0.79%, RSS mean 56.8 MB | Edge B **96.2 ms**, buffered `[0, 0.2667] s`; all 20 raw clients ok (16 primed frames, 1 key each); host CPU mean 0.68%, RSS mean 32.9 MB (max 33.0 MB) |
| Slow network: 1 Mbps / 150 ms RTT CDP throttle, Edge B joins static | **Timed out** after 12 s (buffered `[0, 0.0667] s`, stats `idle · 0.0 Mb/s · 33 ms`; page load→join 608.6 ms) | **5378.9 ms** to first presented frame, buffered `[0, 0.2833] s`, stats `6 fps · 0.8 Mb/s · 133 ms` (page load→join 609.4 ms). Tradeoff: must download the ~0.25 s burst (~450 KB) before playback; at 1 Mbps that is ~4–5 s |
| Old device: CDP CPU throttling 6×, Edge B joins static | **Timed out** (0 frames, buffered `[0, 0.05] s`) | **91.2 ms**, buffered `[0, 0.2667] s`, 0 errors |
| First viewer / tap regression: raw warm burst + sole Edge passive preload → tap | raw init 2.96/key 3.21/all 15 frames 3.49 ms; tap→presented 31.9 ms, preload buffered `[0, 0.25] s` | raw init 2.12/key 2.52/all 15 frames 2.74 ms; tap→presented 4.9 ms, preload buffered `[0, 0.25] s`; 0 errors |

Notes: raw A/B frame times are relative to the client's `join` send (WebSocket
handshake + loopback RTT ~1–3 ms after TCP connect). Headless Edge MSE reports
`readyState 1` on some static snapshots even after `requestVideoFrameCallback` fires
(a Chromium headless quirk also present in the baseline captures); presented-frame
callbacks and buffered ranges are the playback evidence. The throttle run shows the
expected cost of priming on a very slow link: instead of never presenting after a
single keyframe, the new viewer downloads a ~0.25 s burst and then plays.

Regression checks (`bench/results/10wh-live-join-regressions.json`): `scripts/test-config.sh`
249 passed / 0 failed; `code-entry-test.mjs` 10/10 checks ok; `geometry-report-test.mjs`
11/11 ok; `codec-fallback-test.mjs` 2/2 ok; single-viewer `ws-bench.mjs` median
firstKey 4.45 ms; `browser-click-bench.mjs` median tap→presented 27.3 ms; CPU static
mean 0.05% / RSS 38.7 MB; `launch-bench.mjs` median health/WS ready 34.8/35.1 ms,
first frame 732 ms under current host load.

### Reproduce

```bash
cd /Users/autumn/.local/share/opencode/worktree/818e8e/10wh-live-join-anchor
swift build -c release
# AFTER (run with no other SecondScreen instance active; uses 19787/19788 and cleans up)
node bench/live-join-bench.mjs --binary .build/release/SecondScreen --mode all \
  --tag after --out bench/results/10wh-live-join-after.json
# BEFORE (unfixed main binary)
node bench/live-join-bench.mjs --binary /Users/autumn/secondscreen/.build/release/SecondScreen \
  --mode all --tag before --out bench/results/10wh-live-join-before.json
# Optional standalone raw WS second-viewer burst probe (host already running on wsPort):
node bench/live-join-ws.mjs 19788 123456 --wait-ms 1500
```


## Real-tablet small-panel auto-fit fix (2026-12-27)

A physical tablet reported panel CSS **384×845 @3.28×**. The old sanitizer upscaled that
to 480×1056@2, but WindowServer on macOS 15.1.1 attached the virtual display at
960×2112 @1× (forcing the HiDPI mode returned status 1001). Because `CaptureEngine`
requires the display's logical size to equal the requested point size, capture rejected
the 1× display and retried forever (`display 335 reports 960x2112 instead of 480x1056`),
leaving browsers waiting for the warm anchor forever.

Probed directly on the same Mac: `480x1056@2` falls back to 960×2112 @1× and fails
capture, while `640x1408@2`, `640x1384@2`, `640x1320@2`, `640x854@2`, `854x640@2` and
`480x1056@1` all attach and capture at the requested pixel size. Fix:

- Sanitizer floor raised to **short side ≥ 640 pt, long side ≥ 800 pt**. The reported
  tablet geometry now sanitizes to **640×1408 @2** (1280×2816 backing), which attaches
  and captures cleanly. Updated pure tests: **275 passed, 0 failed**.
- `CaptureEngine` now also accepts a 1× fallback when its logical width×height equals the
  requested backing pixel size (same pixel stream), instead of retrying a size mismatch
  forever; `VirtualDisplay` logs the 1× fallback explicitly.

Browser end-to-end check (headless Edge/CDP, `gw=384&gh=845&gdpr=3.28`, host started
`--width 1194 --height 834 --scale 2 --auto-size`): host re-fit from
`ok 1194x834@2` to **`ok 640x1408@2`**, virtual display `id=352 640x1408 pt ->
1280x2816 px`, capture started at `1280x2816 @60Hz`, browser video reported
`videoWidth=1280, videoHeight=2816`, `readyState=4`, `buffered=[0, 0.533]`,
`20 fps · 0.7 Mb/s`, 0 page errors; click → first presented frame **1994.7 ms**
(including the auto-fit restart), final `currentTime=0.2739` and advancing.
