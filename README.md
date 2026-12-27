# SecondScreen

Use an iPad (or any device with a modern browser) as a real **extended display** for a Mac
— over the same Wi-Fi **and** over Tailscale, with the tablet talking to the Mac over
plain HTTP. No app, certificate, or driver is needed on the tablet.

Built for this MacBook Air (M2, macOS 15.1.1), originally for an iPad Pro 11"
(1194×834 pt @2x). **Auto-fit** reads the panel size and pixel ratio reported by the
viewer's browser and rebuilds the virtual display to match its aspect ratio — so any
tablet fits, including after rotation — with fixed sizes still available via flags.
**v2** is heavily optimized for startup latency, tap-to-frame response, and CPU use on
both host and client — see [`bench/RESULTS.md`](bench/RESULTS.md) for measured
before/after numbers.

```
┌──────────────────────────── MacBook Air ────────────────────────────┐
│ Auto-fit          →  browser reports panel CSS size × DPR; host      │
│        │              re-execs at a matching, sanitized geometry    │
│ CGVirtualDisplay  →  a real 2× Retina monitor at (1470, 0)          │
│        │                                                             │
│ ScreenCaptureKit  →  captures only that virtual display @ up to 60  │
│        │              (frames arrive on content change)             │
│ VideoToolbox      →  hardware H.264, real-time, no frame reordering │
│        │                                                             │
│ FMP4 muxer        →  ftyp+moov, then one moof+mdat per frame        │
│        │                                                             │
│ Warm anchor cache →  init + 15-frame primed burst (~0.25 s, 410 KB) │
│        │              made while idle, served instantly on join     │
│ HTTP :8787        →  viewer page (plain HTTP, inline HTML/JS/CSS)   │
│ WebSocket :8788   →  cached anchor burst, then sparse live frames   │
└──────────────┬───────────────────────────────┬──────────────────────┘
               │ same Wi-Fi                     │ Tailscale (WireGuard)
               ▼                               ▼
       http://192.168.1.50:8787/         http://100.64.0.10:8787/
               └───────────────┬───────────────┘
                               ▼
            iPad Safari / Chrome: enter access code on the page
            Media Source Extensions; preloads the primed anchor behind the overlay
```

No WebCodecs, no HTTPS, no app: the stream is ordinary fragmented MP4 over a WebSocket
and the page uses regular Media Source Extensions, which work over plain HTTP.

## Build and run

Requirements: macOS 14+, Xcode Command Line Tools (Swift 6; no full Xcode needed),
Homebrew not required.

```bash
cd ~/secondscreen

# Quick run from terminal (menu-bar icon + logs + Ctrl-C to quit)
swift build -c release
.build/release/SecondScreen --access-code 123456
```

Startup banner prints links for every reachable address, for example:

```
Open one of these on the tablet (Safari/Chrome) and enter access code 123456:
  LAN [en0]:         http://192.168.1.50:8787/
  Tailscale [utun5]: http://100.64.0.10:8787/
The page asks for the code on first open; old ?k=… links still work too.
```

On the tablet just open **`http://192.168.1.50:8787/`** (or the Tailscale address
`http://100.64.0.10:8787/`) — no query string or link copying needed. The page asks
for the access code shown in the Mac's menu bar / banner; type it and press
**Connect**. The accepted code is remembered in that browser, and the Mac's default code
is generated once and saved, so later visits just show the **Tap to connect** overlay
while the stream prewarms — no retyping. The `?k=…` links still work too: they skip
the prompt. If the Mac was launched with a different explicit code (or an old bookmarked
link has a stale code), the page clears the stale code and falls back to the code prompt
so you can type the current one.

On the first connection the host **auto-fits** the virtual display to the tablet's
reported panel size and pixel ratio (see [Auto-fit](#auto-fit-any-device--rotation)); if
that differs from the startup geometry the host rebuilds itself at the matching size
(~0.3–0.7 s) and the page reconnects automatically. With the bare URL, pressing
**Connect** starts streaming right away; with a `?k=` link the cached desktop frame
preloads behind the overlay and tapping hides the overlay immediately and resumes live
updates. On iPad, *Share → Add to Home Screen* is recommended for a chrome-free
fullscreen window (use the bare URL there; it asks for the code once, then remembers it).
Tap the screen for a small HUD (idle/fps · Mb/s · lag + **Fullscreen**).

### Build the .app (menu-bar app, no terminal needed)

```bash
scripts/build-app.sh --install     # builds dist/SecondScreen.app and copies to /Applications
open -a SecondScreen
```

`SecondScreen` lives in the menu bar (no Dock icon). Its menu shows the access code
(with **Copy access code**) and bare LAN/Tailscale URLs (click a URL to open it on the
Mac; "Copy … link" puts the bare URL on the clipboard for the tablet — no `?k=`
needed), connected-device count, a **Low-impact mode (30 fps max)** toggle,
**Open Log** (`/tmp/secondscreen.log`), and **Quit SecondScreen**.

To launch with options (fixed access code, starting size, etc.):

```bash
open -a SecondScreen --args --access-code maple
open -a SecondScreen --args --access-code maple --width 834 --height 1194 --auto-size
open -a SecondScreen --args --low-impact
```

(Quit the running instance first; `open` reuses an existing process. Plain `--width`,
`--height`, or `--scale` makes the geometry fixed unless `--auto-size` is also passed.)

### Screen Recording permission & sleep behaviour

SecondScreen asks macOS for **Screen Recording** permission on first launch. If the log
says `capture not ready: …`, enable **SecondScreen** in **System Settings → Privacy &
Security → Screen Recording** and relaunch if macOS requires it. Once effective, the
capture supervisor picks it up automatically.

- The app is ad-hoc signed. Rebuilding changes its signature, which can reset the grant;
  toggle SecondScreen off/on in Screen Recording settings afterwards.
- While at least one **active** viewer is connected, SecondScreen holds
  `PreventUserIdleDisplaySleep` + `PreventUserIdleSystemSleep` power assertions so the
  Mac doesn't put its display to sleep and freeze ScreenCaptureKit. The assertions are
  released when the last viewer leaves. Passive preloaded pages do not hold them.
- If the Mac's display does sleep while nobody is actively viewing, capture stalls;
  when the Mac wakes, the capture supervisor restarts capture automatically. Holding a
  preloaded tab and tapping while the Mac is asleep will wait for the Mac to wake.

## Options

```
--width <pts>         Starting logical width in points (default 1194)
--height <pts>        Starting logical height in points (default 834)
--scale <1|2>         Starting backing scale, 2 = HiDPI/Retina (default 2)
--auto-size           Fit the virtual display to the tablet's reported panel and
                      rotation (default unless --width/--height/--scale are given)
--no-auto-size        Keep the --width/--height/--scale geometry fixed
--fps <24-120>        Maximum frame rate (default 60). Effective rate is capped to
                      min(--fps, 30) by low-impact/Low Power/thermal mode
--low-impact          Low-impact mode: cap at 30 fps (also a menu-bar toggle)
--no-low-impact       Turn the manual low-impact toggle off (default)
--auto-low-impact     Auto-cap to 30 fps in Low Power Mode or serious/critical
                      thermal pressure (default on)
--no-auto-low-impact  Disable the automatic Low Power Mode / thermal cap
--stream-scale <0.25-1.0>
                      Fraction of display backing pixels captured/encoded (default
                      1.0); 0.5 = 1x stream from a 2x display, 0.75 = 1.5x
--codec <h264|auto|hevc>
                      Video codec (default h264 for widest browser support).
                      auto = HEVC first with automatic H.264 fallback if the page's
                      MSE rejects HEVC; hevc = force HEVC
--bitrate <bps>       Video target bitrate (default 16000000 = 16 Mb/s)
--name <text>         Display name in System Settings (default SecondScreen)
--no-arrange          Do not place the display to the right of the main one
--no-cursor           Hide the pointer in the stream
--http-port <port>    HTTP viewer port (default 8787)
--ws-port <port>      WebSocket port (default http-port + 1)
--access-code <code>  Fixed code typed on the page (or ?k=code) for this launch; default is a
                      saved random 6-digit code reused across launches
--no-token            Disable the access code (trusted network only)
--verbose             Extra diagnostics (pipeline/session logs)
--help                Show help
```

Examples:

```bash
# Auto-fit (default): starts at 1194×834 @2 and adapts to the tablet's panel
SecondScreen

# Fixed iPad Pro 11" portrait (no auto-fit)
SecondScreen --width 834 --height 1194

# Start portrait, then still auto-fit other tablets / rotation
SecondScreen --width 834 --height 1194 --auto-size

# Fixed iPad Pro 12.9"/13" landscape at native 1366×1024 @2 (needs --fps 30)
SecondScreen --width 1366 --height 1024 --fps 30

# Lower bandwidth / weaker Wi-Fi (also doubles the resolution budget at 30 fps)
SecondScreen --fps 30 --bitrate 8000000

# Low-impact mode: 30 fps cap, or ignore Low Power Mode auto-capping
SecondScreen --low-impact
SecondScreen --no-auto-low-impact

# 1x-size stream from a 2x display (4× fewer encoded pixels / decode work)
SecondScreen --stream-scale 0.5
SecondScreen --stream-scale 0.75 --low-impact
SecondScreen --codec auto

# Fixed simple code for a Home Screen bookmark
SecondScreen --access-code maple
```

### Low-impact & adaptive 30 fps

The remaining motion-time cost is mostly client H.264 decode and virtual-display
compositing, so SecondScreen can cap the stream at 30 fps:

- **Automatic:** in macOS **Low Power Mode**, or when thermal state is **serious** or
  **critical**, the effective fps becomes `min(--fps, 30)` (default on; disable with
  `--no-auto-low-impact`). Low Power Mode and thermal-state changes are observed at
  runtime: when the sanitized geometry stays the same, the host applies the new rate
  **in place** (encoder/muxer timeline, pipeline pacing, server `hello` fps and menu
  summary update immediately on main in a few ms–tens of ms; ScreenCaptureKit stream
  interval then virtual-display refresh complete asynchronously off-main in ~0.1–0.4 s)
  with the same PID/display ID and no client reconnect. The display refresh is polling-
  verified in the background; if CoreGraphics still rejects/mismatches it, the stream
  fps change stays in-process and logs a warning rather than reconnecting clients. Only
  when the rate change alters the sanitized geometry (e.g. 1366×1024 @2 expands at
  30 fps) does it cleanly re-exec (same PID, ~0.5 s client reconnect). See
  `bench/RESULTS.md` for the measured before/after.
- **Manual:** menu-bar icon → **Low-impact mode (30 fps max)**, or launch with
  `--low-impact` (`--no-low-impact` turns the manual toggle off). Manual mode works
  even when automatic capping is disabled and is preserved across auto-fit/restarts.
- `--fps` is the requested maximum; effective fps is `min(requested, 30)` while a cap
  is active (a custom `--fps 24` stays 24 and is unchanged). The menu summary always
  shows the effective fps; the menu checkbox reflects the manual toggle (automatic
  capping still applies when Low Power Mode/thermal pressure triggers it).
- The geometry sanitizer and auto-fit use the **effective** fps, so 30 fps regains
  H.264 budget: e.g. 1388×970 @2 fits at 30 fps where 60 fps downscales to 1224×856.
  The canonical requested panel geometry is preserved and re-sanitized whenever fps
  changes, so dropping to 30 fps can restore the larger resolution and leaving
  low-impact re-sanitizes it back for 60 fps; an in-place rate change therefore happens
  only when the sanitized geometry is unchanged (otherwise the clean re-exec path
  rebuilds the display at the new sanitized size).
- Roughly halves virtual-display refresh, capture/encode work, keyframe bursts and
  client decode; in profiling, WindowServer CPU during cursor motion on the virtual
  display was median ~24% at 30 Hz vs ~40% at 60 Hz. Tradeoff: 30 fps motion cadence.

### Stream resolution scale (quality vs decode/bandwidth)

`--stream-scale <0.25-1.0>` (default `1.0`) decouples the captured/encoded stream
from the virtual display's full backing resolution:

- `0.5` streams a 2x display at **1x pixel dimensions** (4× fewer encoded/decoded
  pixels); `0.75` gives 1.5x pixels; `1.0` is the full Retina stream. Fractions are
  clamped to 0.25–1.0 and rounded to even pixel dimensions; screen capture scales the
  display to fill the frame (<0.1% rounding difference, no pillarbox).
- The virtual display and window layout stay at full logical/backing resolution, so
  auto-fit's H.264 budget is evaluated on **stream pixels** while display backing sides
  remain capped at 4096 px. Examples at 60 fps: `1366×1024 @2` stays native with
  `--stream-scale 0.5` (stream 1366×1024) instead of downscaling to 1176×882; even
  `1920×1080 @2` fits natively at 60 fps with a 1920×1080 stream.
- Target bitrate scales with stream pixel area (minimum 1 Mb/s): a 16 Mb/s setting
  becomes 4 Mb/s at `0.5` and 9 Mb/s at `0.75`; `--bitrate` sets the base value.
- Benefits: less ScreenCaptureKit scaling/conversion, encode, network and client decode
  work — useful for decode-bound iPads or weak Wi-Fi. WindowServer still composites the
  full virtual display, so combine with `--low-impact`/30 fps (or a 1x display) when
  main-screen compositor load is the bottleneck.
- The page receives the stream's actual `videoWidth × videoHeight` in `hello` and
  letterboxes it with `object-fit: contain`; remote text is softer at lower scales.
  Auto-fit, low-impact/fps changes, restart args and the menu summary all preserve and
  show the stream scale and effective target.

### Codec policy: H.264 default, HEVC with automatic fallback

The default codec remains **H.264** (`avc1.6400xx`, `avc1`/`avcC` fMP4) for the widest
browser support, legacy v1 pages, and the benchmark/low-res cases where it is smaller.
HEVC (`hvc1`/`hvcC`, hardware Main AutoLevel, RFC 6381 codec strings such as
`hvc1.1.6.L120.B0`) is available via `--codec`:

- `--codec auto`: encode HEVC first. Every `hello` includes `codec` and `autoCodec`.
  The page checks the init codec with `MediaSource.isTypeSupported` (and
  `addSourceBuffer` failures); if HEVC is rejected it sends
  `{"type":"fallback","codec":"h264"}`, shows **Switching codec…**, and the host
  cleanly re-execs with H.264 (same PID, options, code and saved code; ~1s reconnect).
  The fallback choice is kept across later auto-fit/low-impact restarts for that
  launch. On reconnect the page restores the **Tap to connect** overlay.
- `--codec hevc`: force HEVC (no fallback; only use where you know the browser
  decodes HEVC MSE). `--codec h264`: H.264 only (default).
- Old v1 pages do not implement the fallback message, so keep the default H.264 when
  serving legacy pages; `--codec auto` is intended for current Safari/iPad pages.

Measured evaluation (`bench/codec-bench.swift`, synthetic moving screen-like frames,
real `VideoEncoder` + `FMP4Muxer`, no virtual display):

| Scenario (same target bitrate, no drops) | H.264 avg | HEVC avg | Result |
|---|---:|---:|---|
| 2388×1668 @60, 2 s high-motion 2x, target 16 Mb/s | 12.1–13.8 Mb/s | **7.9–10.3 Mb/s** | HEVC **~18–35% lower bitrate** |
| 1194×834 @60, 3 s mostly-flat 1x, target 4 Mb/s | 0.19 Mb/s | 0.48–0.54 Mb/s | H.264 smaller on flat/simple low-res scenes |
| 1194×834 @30, 3 s mostly-flat 1x, target 4 Mb/s | 0.18–0.21 Mb/s | 0.35–0.56 Mb/s | H.264 smaller on flat/simple low-res scenes |

Both codecs' muxed fMP4s decode fully with AVFoundation (180/120 frames at the expected
dimensions); system WebKit reports `MediaSource.isTypeSupported` true for the exact
HEVC codec strings; the fallback flow is covered by `bench/codec-fallback-test.mjs` and
was validated live end-to-end: with a page forced to reject HEVC (`?nohevc=1` test
override), the host logged the fallback request, re-exec'd with H.264 (same PID), and
headless Edge reconnected and played `avc1.640028` at 1194×834, readyState 4.
A separate brief smoke with normal HEVC-capable headless Edge played the HEVC stream
end-to-end (`hvc1.1.6.L120.B0`, MediaSource open, 1194×834, readyState 4). **Real iPad
HEVC playback has not been verified yet**, which is why H.264 stays the default; try
`--codec auto` on the iPad when convenient, and it will fall back to H.264
automatically if MSE rejects HEVC.

### Auto-fit (any device & rotation)

On load (and again on rotation) the viewer page reports the panel's logical size and
pixel ratio: `screen.width`, `screen.height`, and `window.devicePixelRatio`. The host
turns that into a virtual display geometry:

- **Backing scale:** `devicePixelRatio ≥ 1.4` → 2× HiDPI backing, otherwise 1×.
- **Aspect-preserving fit:** logical dimensions are scaled uniformly (small panels are
  scaled *up* to a short side of at least 640 pt and a long side of at least 800 pt —
  WindowServer refuses or mis-sizes smaller virtual display modes; large panels are
  scaled *down* until they fit), rounded to even numbers, with backing sides ≤ 4096 px
  and a macroblock budget within **H.264 level 5.1** at the configured `--fps`:
  ≈ 4.2 MP of backing pixels at 60 fps (16 384 macroblocks/frame) and ≈ 8.4 MP at
  30 fps. The aspect ratio is preserved to within rounding (typically < 0.2% error).
- **Orientation:** `screen.orientation` (falling back to the visible viewport's
  width/height for older Safari) decides which way round the panel's long/short sides
  go. Some iPad configurations report `screen.width/height` in fixed portrait order
  even while held in landscape (and vice versa); the page normalizes that so the host
  never lays the virtual display out sideways by mistake.
- Examples: iPad Pro 11" 1194×834 @2 → **1194×834 @2** (2388×1668, exact); iPad Pro
  12.9"/13" 1366×1024 @2 at 60 fps → **1176×882 @2** (2352×1764; use `--fps 30` for
  native 1366×1024 @2); a 1389×842 @2 panel → **1308×792 @2** (2616×1584, 0.11% aspect
  error); a 1920×1080 @1 panel → **1920×1080 @1**; a 320×240 @1 panel → **852×640 @1**;
  a 320×240 @2 panel → **852×640 @2** (1704×1280 backing); a tablet reporting
  **384×845 CSS @3.28×** → **640×1408 @2** (1280×2816 backing); an iPad reporting raw
  970×1389 @2 while held landscape → **1224×856 @2** at 60 fps (**1388×970 @2** at
  `--fps 30`).
- **When geometry is honored:** when no active viewer is using the current geometry
  (the first page's passive prewarm or first activation), or when the **sole** active
  viewer rotates/resizes and reports a new geometry (debounced ~350 ms on
  `orientationchange` / `screen.orientation` / `resize`). If more than one viewer is
  active, the current geometry stays; viewers with a different aspect ratio are
  letterboxed with `object-fit: contain`. Passive (not yet tapped) pages get at most
  **one** passive auto-fit per launch lineage: a second idle page reporting a
  different panel does not restart the host (it prewarms the current geometry and
  refits normally when the user taps it), so two idle pages can never ping-pong
  process restarts. Measured with two idle pages reporting 1389×842@2 and 1920×1080@1:
  pre-fix did 10 extra re-execs and 16 `/healthz` changes in 10 s, while this build
  stayed at 2 starts total and 0 health changes; tapping a page or joining actively
  still refit normally (`bench/RESULTS.md`).
- **How it changes:** the host cleanly stops capture, the virtual display, and the
  encoder, then **re-execs the same binary** with the new geometry and all current
  options (access code, ports, bitrate, name, `--auto-size`/`--no-auto-size`, etc.).
  The process keeps the same PID, executable identity, and Screen Recording grant.
  The page's WebSocket closes and reconnects automatically to the new resolution:
  `/healthz` shows the new geometry in ~0.3–0.7 s and the page is playing it in
  ~1.2–1.4 s in tests. `/healthz` now returns `ok <W>x<H>@<scale>` (for example
  `ok 1194x834@2`).
- **Display identity:** the virtual display's serial/product ID is derived from the
  geometry so macOS never applies a remembered mode from a previous size; macOS treats
  each geometry as a fresh display, so **windows that were on the virtual display may
  return to the main display after a rotation/refit** — drag them back onto the tablet
  screen. Use a fixed geometry (`--width/--height`) if you need windows to stay put.
- **Fixed geometry:** `--no-auto-size` always keeps the startup geometry. Passing any
  of `--width`, `--height`, or `--scale` also fixes it unless `--auto-size` is given.
- **Older pages:** the v1 page sends no geometry, so the host simply keeps its current
  geometry and streams to it as before.
- **Test overrides:** `?nohevc=1` makes the page reject HEVC init to exercise the
  automatic H.264 fallback (together with `--codec auto`). `?gw=<cssW>&gh=<cssH>&gdpr=<dpr>`
  on the viewer URL pins the
  reported geometry without changing the real `screen` path. Benchmarks use
  `gw=1194&gh=834&gdpr=2` so headless Edge (which otherwise reports its 1× host screen)
  keeps the fixed benchmark geometry and never triggers a refit.

Common iPad panels (all auto-fit by default): Pro 11" → 1194×834, Air 11"/iPad 10 →
1180×820, Pro 12.9"/13" → 1366×1024 (1376×1032 on the 2024 M4 13"). The stream is
letterboxed with `object-fit: contain` if the viewport does not match exactly.

## Network: Wi-Fi and Tailscale

- The HTTP and WebSocket listeners bind to the IPv4 wildcard (`0.0.0.0`) on ports
  **8787** and **8788**, so they answer on every reachable Mac IPv4 address. (An explicit
  IPv4 protocol-stack option is used; the default dual-stack listener did not accept
  connections to the Tailscale `utun` address on this Mac.)
- **Same Wi-Fi:** open the LAN URL (`http://192.168.1.50:8787/...`). No internet needed.
- **Remote / different network:** open the Tailscale URL (`http://100.64.0.10:8787/...`)
  with the Tailscale app connected on both the Mac and the iPad. Tailscale's WireGuard
  tunnel encrypts the plain HTTP traffic in transit, and usually connects directly
  without a relay.
- At startup the app probes each local IPv4 address in **parallel (80 ms timeout)** and
  only prints links that actually accept connections on this Mac (filtering stale
  secondary aliases). The probe runs behind the capture launch so it never delays it.
- Ports: HTTP 8787, WebSocket 8788. If the macOS firewall is enabled, allow incoming
  connections for SecondScreen. Both ports must be reachable.
- The listener works over IPv4. IPv6 is not used; Tailscale's `100.x` addresses and home
  LANs are IPv4.

### Security notes

- This is plain HTTP, not HTTPS. **On LAN/Wi-Fi the traffic is not encrypted** and, if
  you use a `?k=` link, the access code is in the URL. Use it on networks you trust;
  over untrusted networks use Tailscale (which encrypts the link) or don't use it.
- The default access code is a random 6-digit code generated on first run and saved in
  `~/Library/Application Support/SecondScreen/access-code.txt` (mode 0600) so it stays
  the same across relaunches. It is required by the WebSocket `join` (both passive and
  active) whenever `--access-code` is in effect. The HTTP page itself can be opened at
  the bare URL (it contains no display content); it prompts for the code and the stream
  stays blocked until the WebSocket join authenticates. It is not strong authentication
  over plain HTTP.
- The browser remembers an accepted code in its `localStorage` for that origin and
  clears it automatically when the Mac rejects it. On a shared tablet, clear the site
  data (or use a private tab) to forget it.
- Use `--access-code <code>` for a memorable fixed code for that launch, or `--no-token`
  only on a network you trust (with `--no-token`, the bare URL connects without asking
  for a code). To rotate the saved default, delete the `access-code.txt` file above and
  relaunch.
- The server exposes your virtual display's content to anyone who has the URL/code.

## Using it

1. Start SecondScreen. A **SecondScreen** virtual monitor appears in **System Settings →
   Displays** and is automatically placed to the **right of the built-in display**, so the
   desktop is extended (not mirrored). If you prefer to arrange it yourself, pass
   `--no-arrange` and drag the rectangles in System Settings (macOS remembers for that
   display identity).
2. Drag windows onto the second display, or move the pointer past the right edge of the
   MacBook screen with your trackpad/mouse. The cursor is drawn into the stream.
3. On the iPad open **`http://<mac-ip>:8787/`** (no `?k=` needed) and enter the access
   code shown in the Mac's menu bar / banner, then press **Connect**. The code is checked
   by the WebSocket join and the stream starts immediately. (If you instead open a
   `?k=<code>` link, there is no prompt: the page immediately opens a **passive**
   WebSocket and preloads the primed anchor — init + 15 frames ≈ 0.25 s of buffer —
   without starting live encoding, and **Tap to connect** hides the overlay instantly
   and activates.)
   - A wrong code keeps the prompt up with "Invalid access code" and the rejected value
     selected, so you can just type the current code and retry. A stale bookmarked
     `?k=` link falls back to the same prompt.
   - If the stream is idle only a small heartbeat P-frame is sent every 5 s; when
     anything changes on the Mac, a frame is encoded and delivered right away.
   - The accepted code is saved in the browser, so reopening the bare URL or the Home
     Screen page prewarms behind **Tap to connect** without asking again while the Mac
     keeps that code. A wrong/stale code is cleared and prompts for the new one.
   - The page reconnects automatically after Wi-Fi blips, sleep, or switching apps.
   - Tap the video for the HUD and **Fullscreen**; or use *Add to Home Screen* for a
     chrome-free fullscreen window (status bar style is configured).
4. Set **Settings → Display & Brightness → Auto-Lock → Never** (or use Guided Access)
   while using it as a monitor; Screen Wake Lock requires HTTPS, so the page cannot keep
   the iPad awake over HTTP. The Mac side stays awake automatically while a viewer is
   active.
5. Quit the Mac app (Ctrl-C in terminal, or **Quit SecondScreen** in the menu bar). The
   virtual display disappears and the ports are released.

The display is **output-only** from the iPad: no touch/mouse input is sent back. Use the
Mac's own keyboard, trackpad, or mouse to work on the extended desktop.

## How it works

### Startup (fast path)

`main.swift` orders startup for minimal time-to-first-frame:

1. HTTP + WebSocket listeners start first (page/health answers in ~22 ms).
2. `StreamPipeline.start()` creates the VideoToolbox session **asynchronously** on the
   encode queue while the main thread attaches the virtual display (`CGVirtualDisplay`
   init/apply + active poll at 2 ms + mode check/arrangement).
3. Capture is launched before address probing or UI construction; reachability probes run
   in parallel (80 ms cap) behind it; `NSApplication`/menu-bar setup happens last.
4. `CaptureEngine` fetches `SCShareableContent`, validates the display's logical size and
   starts an `SCStream` with `pixelFormat = 420v`, `queueDepth = 3`, cursor included.
5. As soon as the encoder and first captured frame are ready, the warm anchor is built
   (15 frames: 1 keyframe + 14 real P-frames, ~0.25 s) and cached. On this Mac steady
   launch→first-captured-frame is ~290–310 ms (log timeline: display ~113 ms, capture
   started ~269 ms, first frame ~282 ms) vs ~700–720 ms in v1.

### Virtual display

`VirtualDisplay.swift` + `Sources/VirtualDisplayBridge` wrap the private CoreGraphics
`CGVirtualDisplay` API (same family DeskPad/BetterDisplay use) in a small Objective-C
bridge. It requests a HiDPI mode at the requested point size, verifies the backing scale
(and forces the exact mode through a display transaction if WindowServer chooses
anything else), breaks any mirroring, and places the screen to the right of the main
display with `CGConfigureDisplayOrigin`. The display's serial/product identity is
derived from the geometry, so each auto-fit size is a distinct display that cannot
inherit a stale remembered mode from another size or orientation.

### Encoder & muxer

- **Encoder** (`VideoEncoder.swift`): hardware H.264 (`VTCompressionSession`, High profile
  AutoLevel, real-time, no frame reordering, max frame delay 0, CABAC). The standard
  real-time rate-control mode is used rather than the low-latency variant because the
  low-latency mode dropped forced keyframes under join/leave churn (delaying warm
  anchors by 300 ms–1 s); the real-time mode is drop-free in the final benchmarks. The
  encoder PTS is a contiguous frame counter (not wall time) and the MP4 timeline is
  produced by `FMP4Muxer`. Keyframes are emitted for the warm anchor, on join/resync,
  and at least every **2 s of the encoded media timeline** (frame-count based, so a
  sparse idle stream barely triggers any). Periodic keyframes are deliberately kept:
  iPad Safari's MSE needs a recent random-access frame to seek after buffer eviction
  or latency catch-up, otherwise playback could stall until the next reconnect.
  Capture and encoding run at `userInitiated` QoS so they yield to WindowServer/UI on
  the main display, and ScreenCaptureKit uses its opaque-frame path (`shouldBeOpaque`).
  If the main display still feels busy on a loaded Mac, `--fps 30` roughly halves
  virtual-display composition and encode cost.
- **Muxer** (`FMP4Muxer.swift`): minimal fragmented MP4: `ftyp+moov` init segment with an
  `avc1` sample entry + `avcC` + `mvex/trex`; one `moof+mdat` per frame with a single
  sample. Browsers feed it to MSE in `sequence` mode.

### Pipeline (CPU + latency)

`StreamPipeline.swift` keeps all state on one serial queue; VideoToolbox calls run on a
separate serial encode queue and outputs are re-ordered by token.

- **Primed warm anchor cache:** with no active viewers, the pipeline encodes a keyframe
  plus 14 P-frames (~0.25 s) and caches `init + 15 frame packets` at decode time 0. The
  last cached frame is the encoder's latest output, so the next live P-frame is a valid
  delta from it. When the last viewer leaves, the cache is invalidated and a fresh
  anchor is built (~180 ms) so reconnect joins are instant. The 15-frame burst satisfies
  browser MSE startup-buffer requirements (~0.2 s in Chromium) so a tap presents
  immediately.
- **Live-join primed burst:** while live, `StreamHub` keeps a rolling keyframe-anchored
  burst (seeded from the idle anchor, reset on every keyframe, capped at ~0.5 s) so a
  second viewer joining a static screen starts instantly. When no valid burst exists,
  an explicit `requestKeyframe()` encodes the forced key and then ~14 P-frames from
  the newest captured frame (to the warm-anchor target) for all active clients;
  periodic VideoToolbox keyframes do not trigger synthetic frames. Dropped outputs
  discard following P-frames until a fresh forced key succeeds.
- **Sparse idle streaming:** with viewers connected, frames are encoded when new
  captured frames arrive (ScreenCaptureKit emits on content change), paced to at most
  `--fps`. If nothing changes, only a tiny P-frame heartbeat goes out every 5 s. No
  timer/encoding runs with zero viewers. Motion resumes full-rate encoding immediately.
- **Token ordering:** every encode carries a token + mode (warm/live); outputs are
  processed strictly in submission order, stale live outputs from ended sessions are
  discarded, and a warm anchor resets the muxer timeline to 0. Dropped live outputs
  discard following P-frames until a fresh forced key retry succeeds (warm anchor
  retries back off exponentially).
- **Stats:** `[pipeline]` and `[server]` lines log encode/capture/drop/bitrate and
  active/passive counts every 10 s while viewers are present.

### Server & protocol

`StreamHub.swift` is an `NWListener` HTTP server (page + auth + `/healthz`) and an
`NWProtocolWebSocket` WebSocket listener, both bound IPv4.

- HTTP `/` (and `/index.html`) serves the viewer page with **200 regardless of query
  string**, so the bare URL works and the page can ask for the code. `?k=<code>` is
  optional: existing links skip the prompt, and the page sends the code in the
  WebSocket `join` either way.
- Access code is required by the WebSocket `join` (text JSON
  `{"type":"join","code":"…","passive":true|false,"width":…,"height":…,"dpr":…,`
  `"geometry":{"width":…,"height":…,"dpr":…},"ua":…}`). A wrong code gets
  `{"type":"error","message":"Invalid access code"}` and a closed socket; the page
  responds by showing the code prompt with the rejected code selected.
- **Passive prewarm:** `passive:true` gets `hello` plus the cached anchor burst if
  available, but is not counted as a viewer and starts no encoding. It can be activated
  later with `{"type":"activate"}`.
- **Active viewers:** the first active viewer receives the cached anchor burst (`init` +
  key + P frames) immediately; if a client joins while the anchor is being built it is
  started the moment `handleCache` fires. A viewer joining an already-live stream gets a
  coherent rolling live burst (latest keyframe + P-frames up to ~0.25 s) immediately
  when one is valid; otherwise it gets the latest `init` + a fresh forced keyframe
  followed by ~0.25 s of primed P-frames emitted to all active clients (existing
  clients stay reference-synchronized). Multiple viewers are supported; only active
  viewers count.
- **Auto-fit geometry:** `geometry` in `join` (and later `{"type":"geometry","geometry":
  {"width":…,"height":…,"dpr":…}}` messages) is passed to `GeometryCoordinator` when no
  active viewer exists or from the sole active viewer; on a mismatch the hub holds that
  client without caching/activating and the coordinator re-execs the process at the
  sanitized geometry. `/healthz` returns `ok WxH@scale` (e.g. `ok 1194x834@2`).
- **Keepalive:** WebSocket protocol pings + a text `{"type":"keepalive"}` every 2 s keep
  the page's 6 s stream watchdog satisfied during static stretches; clients silent for
  8 s are dropped. Live frames use up to 3 in-flight sends per client; skipped frames
  force a fresh keyframe request.
- **Cache invalidation:** when the last active viewer disconnects, the cached anchor
  and rolling live burst are cleared and the pipeline builds a fresh anchor. The live
  burst is also reset on every keyframe, invalidated on a new `init` or when it grows
  past ~0.5 s of media, and the pipeline builds a primed forced-key burst on demand.

Binary server→browser messages:

```
Init:  [0x02][u8 codecLen][codec ASCII, e.g. "avc1.640033"][ftyp+moov...]
Frame: [0x03][u8 isKeyframe][moof+mdat...]
```

Cache burst = one Init followed by 15 Frame messages (1 key + 14 P, 0.25 s timeline).
Text server→browser: `{"type":"hello",...}`, `{"type":"error","message":…}`,
`{"type":"keepalive"}`. Browser→server: `join`, `activate`, `geometry`, `sync`,
`stats`, `log`.

### Browser client

`WebPage.swift` is an inline HTML/CSS/JS page:

- Access code entry: when the URL has no `?k=` and the host requires a code, the
  overlay shows a code field (numeric keypad for all-digit codes, full keyboard for
  alphanumeric codes) and **Connect**, and opens no WebSocket until submitted. Submitting
  validates the code in a single active `join` and starts playback immediately; wrong
  codes keep the prompt up with the message "Invalid access code" and the rejected value
  selected for quick correction. The keyboard Go/Enter key submits, and any overlay
  (code entry/reconnecting/errors) hides the HUD so it never overlaps the prompt.
  Accepted codes are stored in `localStorage` (`secondscreen.accessCode`) and loaded on
  the next visit, so the bare URL goes straight to passive prewarm + **Tap to connect**
  without prompting; an auth error clears only the rejected saved code and shows the
  prompt with it pre-selected. Existing `?k=` links (and `--no-token` hosts) skip the
  prompt; a rejected `?k=` code falls back to the same prompt. `?autostart=1` never
  bypasses a missing code.
- With a code already available, opens the WebSocket on load and joins **passively**,
  receiving and appending the primed anchor into MSE without starting playback (no
  decode CPU while the overlay is up). The overlay/hint is fully hidden with
  `display:none` when dismissed.
- Panel geometry: `currentGeometry()` reads `screen.width`/`screen.height` and
  `window.devicePixelRatio` (with optional `?gw=&gh=&gdpr=` test overrides), orients the
  long/short panel sides from `screen.orientation` (fallback: viewport orientation) so
  fixed-portrait iPad `screen` reports are corrected, sends it in `join`, and sends
  debounced `geometry` messages on `orientationchange` / `resize` /
  `screen.orientation` changes only when the computed geometry key actually changes
  (toolbar-only resizes don't trigger a refit). On close the key resets so the next
  join always reports fresh geometry.
- On tap: hides the overlay instantly, calls `video.play()` inside the gesture, sends
  `activate`. A `playing` event fires within ~2.5 ms in tests; first post-click frame
  presents in ~12–27 ms.
- MSE setup (`MediaSource` or `ManagedMediaSource`), `sequence` mode, a queued append
  pump, queue limit 80 (for the anchor burst), queue-overflow resync (`sync`), and
  automatic reconnect on close/visibility change.
- Latency control at 10 Hz: one hard catch-up to `end - 40 ms` per media session (for
  the primed start burst / after a resync); afterwards gentle `playbackRate` catch-up
  (1.06× above 100 ms lead, 1.15× above 250 ms), seeking only when drift exceeds
  750 ms. Avoiding repeated MSE seeks keeps Safari's decoder stable. `onUpdateEnd`
  calls tune immediately; a play kick handles Chromium/WebKit leaving a fresh MSE at
  `readyState 1, paused=false`.
- Stall recovery: while playing with future frames buffered, if `currentTime` stops
  advancing for ~1.5 s it nudges playback once; if it stalls again it resets the MSE
  and sends `sync` so the host forces a fresh keyframe.
- CPU: playback starts only when activated (or `?autostart=1`); HUD DOM updates only
  while visible; tune is a no-op until activated; visible HUD/overlay layers use
  `display:none` when hidden so no backdrop-blur compositor work lingers.

## Performance (measured)

Full tables, methods, raw JSON, and reproduction commands are in
[`bench/RESULTS.md`](bench/RESULTS.md) and `bench/results/`. Headline numbers on this
MacBook Air M2 (baseline → optimized):

| Metric | v1 | v2 | Improvement |
|---|---:|---:|---:|
| Launch → first frame (median) | 719.5 ms | **295.8 ms** | **2.43×** |
| Ports ready (median) | 385.7 ms | **21.9 ms** | **17.6×** |
| WS join → keyframe (median) | 78.1 ms | **2.3 ms** | **34×** |
| Tap → `playing` (median) | 75.0 ms | **2.5 ms** | **30×** |
| Tap → first presented frame (median) | 89.1 ms | **24.1 ms** | **3.7×** |
| Host CPU, static streaming | 6.37% | **0.00%** | eliminated |
| Host CPU, active cursor motion | 6.58% | **2.42%** | **2.7×** |
| Client Edge CPU, static streaming (median) | 24.9% | **9.9%** | **2.5×** (at browser's ~11% idle floor) |
| Static stream traffic | ~4.5 Mb/s | **~0** (tiny 5 s heartbeat; 410 KB burst on join) | ~1000× steady-state |

Headless Edge has an idle CPU floor of ~11% on `about:blank`; v1 static streaming added
~14%, v2 adds ~0%. Active motion at ~41 fps remains decode-bound on the client (~25%
tree CPU) but uses ~30% fewer frames and 4× less bandwidth than v1, and host CPU is
still 2.7× lower. See `bench/RESULTS.md` for exact samples and caveats.

A fresh v1.2.3 re-run on 2026-12-25 (while Spotlight `mds_stores` was pegged at ~100% of
a core) confirmed the steady-state wins still hold: WS join → keyframe **2.05 ms**
median, tap → first frame **23.4 ms** median, host static CPU **0.03%** mean, active
motion **426 frames / 1.20 Mb/s / 0 drops**, static traffic **2 frames / 0.00 MB** per
window + 406 KB anchor. Launch → first frame was 961 ms median under that load vs
1,679 ms for the old baseline binary re-run under the same load (1.75× faster; original
idle-Mac v2 was 296 ms). Full table and caveats: `bench/RESULTS.md`.

The launch/tap/CPU numbers above were measured at fixed 1194×834 @2 geometry (benchmark
URLs pin `gw=1194&gh=834&gdpr=2`). Auto-fit adds no per-frame cost; when a tablet's
panel differs from the startup geometry, the one-time refit/rebuild + reconnect took
**0.3–0.7 s** to the new `/healthz` geometry and **1.2–1.4 s** to a page playing the new
video dimensions in the dynamic-geometry test (same PID; details in `bench/RESULTS.md`).

## Verification and tests

Test tooling lives in `bench/` (`bench/RESULTS.md` documents commands):

- `scripts/test-config.sh` (+ `scripts/test-config.swift`) — pure-logic tests that
  compile `VideoCodec.swift` + `Config.swift` + `GeometryCoordinator.swift` +
  `AccessCodeStore.swift` + `VideoEncoder.swift` + `FMP4Muxer.swift`: **273 checks**
  covering CLI
  parsing/defaults, `--auto-size` / `--no-auto-size` / explicit-geometry semantics,
  restart-style args, ports, access codes, clamps, the geometry sanitizer (device cases
  + invariant sweep), `fromClient` validation, access-code file persistence/dedup,
  adaptive low-impact/Low Power/thermal fps capping with geometry re-sanitization and
  same-geometry toggle semantics, passive auto-fit one-shot budget/restart propagation,
  stream-scale dimensions/bitrate/H.264 budget, codec policy, RFC 6381 H.264/HEVC codec
  strings and FMP4Muxer live rate/timeline continuity.
  No app launch or virtual display needed.
- `bench/codec-bench.swift` — synthetic H.264 vs HEVC encoder + fMP4 mux benchmark
  (`bench/results/codec-bench.json`), no virtual display; outputs decodable fMP4s.
- `bench/codec-fallback-test.mjs` — mock-server + headless Edge test of the WebPage
  HEVC→H.264 fallback handshake, overlay switching/restoration and the no-fallback
  error path (`bench/results/v2-codec-fallback.json`).
- `bench/runtime-toggle-test.mjs` — controlled single-display live test for runtime
  low-impact toggling, automatic Low Power Mode/thermal handling (in-process at same
  geometry) and live HEVC→H.264 fallback (`bench/results/10wh-inprocess-fps-runtime.json`).
  Uses test-only env hooks (`SECONDSCREEN_TEST_HOOKS=1` for SIGUSR1 toggle/SIGUSR2
  condition refresh and `SECONDSCREEN_TEST_CONDITIONS_FILE` to supply
  nominal/lowPower/thermal conditions) and `?nohevc=1`; refuses to run if another
  SecondScreen instance is active.
- `bench/inprocess-fps-test.mjs` — controlled live test asserting same-geometry
  low-impact/Low Power toggles apply in-process (no new `SecondScreen starting`, display
  ID unchanged, immediate encoder/pipeline/server/`hello` path <100 ms, async capture +
  display refresh completion at 30/60Hz, active WebSocket viewer stays connected and
  receives frames, rapid 60→30→60 convergence, passive join `hello` reports the new fps)
  while a geometry-expanding 1366×1024@2 toggle still cleanly re-execs
  (`bench/results/10wh-inprocess-fps-after.json`).
- `bench/fps-continuity-browser.mjs` — headless Edge/CDP active-viewer continuity test
  across 60→30→60 toggles during cursor motion, CDP 1.5 Mb/s + 120 ms slow network, and
  6× CPU throttling, asserting zero re-execs/WebSocket reconnects/page errors and
  advancing frames/currentTime (`bench/results/10wh-inprocess-fps-continuity.json`).
- `bench/launch-bench.mjs` — spawns a binary on test ports 18787/18788 and records
  external wall time + log milestones for launch.
- `bench/ws-bench.mjs` — measures WebSocket handshake and join→init/keyframe latency.
- `bench/browser-click-bench.mjs` — headless Edge/CDP tap→overlay/play/first-frame
  latency, with passive preload checks.
- `bench/cpu-bench.mjs` + `bench/cursor-activity.swift` + `bench/edge-floor.mjs` —
  host/client CPU sampling for idle, static streaming, and active cursor motion, plus
  the headless Edge floor.
- `bench/browser-resume.mjs` — idle → cursor movement → verifies frames resume.
- `bench/dynamic-geometry-test.mjs` — headless Edge/CDP device-metrics test of auto-fit:
  initial no-restart match, orientation rotation, arbitrary/aspect-sanitized panels,
  small 1×/2× upscale, large 60 fps cap, 1× panel, same PID across `execv`, correct
  video dimensions, aspect error, and a quiescence check for restart loops
  (`bench/results/v2-dynamic-geometry.json`).
- `bench/no-auto-size-test.mjs` — verifies `--no-auto-size` ignores a very different
  reported panel (geometry, PID, video dims, and log stay fixed); run it against a test
  host started with `--no-auto-size` (step 8 in `bench/RESULTS.md`).
- `bench/code-entry-test.mjs` — no virtual display needed: serves the real WebPage
  template from a mock HTTP/WebSocket server and drives headless Edge to verify bare-URL
  code prompt, wrong-code error/retry, correct-code active start + save, saved-code
  auto-prewarm on the bare URL, `?k=` passive prewarm + tap, stale `?k=` fallback,
  stale saved-code clearing, alphanumeric codes, `?autostart=1` not bypassing a code,
  and `--no-token` skipping the prompt (`bench/results/v2-code-entry.json`).
- `bench/geometry-report-test.mjs` — no virtual display needed: same mock-server setup
  verifies the page's geometry messages side of auto-fit — join geometry from
  `screen.width/height × devicePixelRatio`, unchanged resize ignored, rotation sends one
  debounced `geometry` message, reconnect re-reports current geometry, DPR change on
  resize, URL `gw/gh/gdpr` overrides pinning geometry, partial overrides ignored, and
  fixed-portrait/fixed-landscape raw `screen.width/height` reports corrected from the
  viewport/orientation in both directions (`bench/results/v2-geometry-report.json`).
- `bench/legacy-client-test.mjs` — serves the **v1 page** from the baseline binary
  against the new server to verify backward compatibility (set `LEGACY_WS_PORT=18788`
  to target a test host on 18787/18788; the v1 page sends no geometry).
- `scripts/test-client.mjs` — raw WebSocket protocol test; records fMP4 to a file.
- `scripts/validate.swift` — decodes a recorded fMP4 with AVFoundation and reports
  dimensions/frame count.
- `scripts/browser-smoke.mjs` — quick headless Edge smoke test + screenshot.

Observed after the final changes: AVFoundation decoded live captures at 2388×1668,
60 fps; headless Edge and real Safari (WebKit) both played the primed MSE stream with
zero console errors; v1 legacy page reconnected and streamed; Safari reported `lag 0 ms,
buffered 0.27 s` and then received live cursor-motion frames; resume test advanced
playback after cursor motion (saved in `bench/results/v2-resume.txt`); `--autostart=1`
works for benchmarks/kiosk; power assertions were verified while a viewer is connected.
Dynamic geometry: the initial 4-step auto-fit run passed (1194×834 @2 no restart,
rotation to 834×1194 @2, 1389×842 @2 → 1308×792 @2 with 0.11% aspect error, 1920×1080
@1), preserving the PID with zero page errors; `--no-auto-size` stayed fixed; the v1
legacy page still played against the new auto-fit server; benchmark scripts with
`gw/gh/gdpr` overrides showed no auto-fit restarts. Small panels now upscale to a
short-side ≥ 640 pt / long-side ≥ 800 pt floor (480×1056@2 was found in the field to
attach at 960×2112 @1× and stall capture; 640×1408@2, 640×1384@2, 640×854@2 and
852×640@1 all attach at 2×). Capture also accepts an exact backing-pixel 1× fallback
instead of retrying a HiDPI size mismatch forever. The extended small-panel/large-panel auto-fit rerun is
pending because it requires live virtual-display churn.

Access-code entry: `bench/code-entry-test.mjs` passed all **10 steps** (bare URL prompt
with no WebSocket opened, wrong code error + prompt retained without reconnect, correct
code active join + start + save, saved-code auto-prewarm on the bare URL, `?k=` passive
prewarm + tap activation, stale `?k=` fallback, stale saved-code clearing, alpha code
entry, `?autostart=1` not bypassing the code, and `--no-token` skipping the prompt)
with zero page errors. Geometry reporting: `bench/geometry-report-test.mjs` passed all
**11 steps** (join geometry 1194×834@2, unchanged resize ignored, rotation → one
debounced geometry message in ~360 ms, reconnect re-report, DPR change, pinned
overrides, 1389×842@2 → 842×1389@2 rotation, partial override ignored, and raw
fixed-portrait/fixed-landscape screen reports corrected from viewport orientation in
both directions) with zero page errors.
Host priority tuning: a short single-display profile showed the host app at 0.4–3.7%
CPU during active cursor motion; the v1.2.1 no-periodic-keyframe experiment was later
reverted in v1.2.3 (2 s keyframes restored for Safari playback stability), and full
benchmark tables were not rerun to avoid virtual-display churn. Config/sanitizer/
persistence/adaptive-fps/stream-scale/codec logic: `scripts/test-config.sh` passed all
**249 checks** with no app launch or display creation. Mock page tests pass (code entry
10/10; geometry reporting 11/11; codec fallback 2/2 with zero page errors). A brief
single-display live check (one virtual display, cleaned up afterward) validated
`--low-impact --stream-scale 0.5`: log showed `low-impact cap: 30 fps (requested 60) —
low-impact mode`, hardware encoder `1194x834 @30Hz, target 4 Mb/s`, virtual display
`2388x1668 @30Hz`, capture `1194x834 @30Hz (stream 0.5× ...)`, first frame
`1194x834`, warm anchor 8 primed frames/91 KB, and headless Edge decoded
`videoWidth=1194 videoHeight=834` with `avc1.640020`, readyState 2, playing, zero
errors. A controlled live `bench/runtime-toggle-test.mjs` session (single display, six
re-execs under the same PID, cleaned up afterward) then passed every step: manual
SIGUSR1 low-impact on → 30 fps/30Hz HEVC, off → 60 fps/60Hz; lowPower condition →
30 fps/30Hz with `Low Power Mode` reason; thermalHot while already capped only logged
`adaptive conditions: 30 fps (thermal pressure)` with no restart; nominal restored
60/60Hz; then `?nohevc=1` page forced live HEVC→H.264 fallback, host logged
`switching to H.264 after browser codec rejection`, re-exec'd with `avc1.640028`, and
reconnected Edge played 1194×834 readyState 4. Codec benchmark + fallback mock tests
pass; real iPad HEVC playback is still unverified. Mock page tests (code entry
10/10, geometry 11/11) validate page JS syntax and behavior but do not exercise real
iPad MSE decoding; the keyframe/stall-recovery fix needs a live iPad playback check.

Run host apps with `SECONDSCREEN_NO_UI=1` for headless automation (skips the menu-bar
item).

## Files

```
Package.swift
Sources/VirtualDisplayBridge/   ObjC wrapper + private CGVirtualDisplay declarations
Sources/SecondScreen/
  main.swift                    startup ordering, auto-fit re-exec, in-process fps updates, menu bar
  VideoCodec.swift              CodecMode / VideoCodec enums (H.264, HEVC, auto)
  Config.swift                  CLI parsing, sanitizer, adaptive fps, stream scaling, codec
  AccessCodeStore.swift         saves/reuses the default access code across launches
  FrameRateSync.swift           coalesced background SCStream + display refresh sync
  GeometryCoordinator.swift     dedupes geometry reports, sanitizes with current fps, triggers re-exec
  Log.swift                     stdout + /tmp/secondscreen.log
  VirtualDisplay.swift          creation, HiDPI/mode check, un-mirroring, arrangement, refresh update
  CaptureEngine.swift           ScreenCaptureKit stream (queueDepth 3, 420v), live frame-interval updates
  VideoEncoder.swift            hardware H.264/HEVC real-time encoder (token API, drops, live fps)
  FMP4Muxer.swift               mp4 boxes / fragmented segments, live per-sample duration
  StreamPipeline.swift          warm primed anchor, sparse/heartbeat pacing, token order
  StreamHub.swift               HTTP + WebSocket, passive/active clients, cache, code auth
  PowerAssertion.swift          keeps display/system awake while viewers are active
  NetInfo.swift                 IPv4 discovery, labels, parallel reachability probe
  WebPage.swift                 inline viewer (saved code entry, geometry, passive preload, MSE, tune, HUD)
  MenuBarController.swift       status item menu + UIRelay
Resources/Info.plist, AppIcon.icns
bench/                          benchmark scripts, baseline binary, results + RESULTS.md
scripts/build-app.sh            build + ad-hoc sign dist/SecondScreen.app (--install)
scripts/make-icon.sh / .swift   regenerate the icon
scripts/test-config.sh / .swift pure Config parser + geometry sanitizer tests (no display)
scripts/test-client.mjs, validate.swift, browser-smoke.mjs
```

## Limitations & notes

- **Private API:** `CGVirtualDisplay` is undocumented (as used by DeskPad/BetterDisplay).
  It works on macOS 15.1.1 here; a future macOS update could change or remove it.
- **Output only:** no touch or Apple Pencil input back to the Mac. The Mac's pointer
  crosses onto the virtual display normally.
- **Auto-fit is per sole/first viewer:** the display refits on the first page's prewarm
  or activation and when the sole active viewer rotates; with multiple active viewers
  the geometry stays put and different aspect ratios are letterboxed. Rotating or
  refitting tears down and re-creates the virtual display, so reconnect takes ~0.3–0.7 s
  to `/healthz` (~1.2–1.4 s to the page playing) and macOS may move windows that were
  on it back to the main display. Use `--width/--height/--scale --no-auto-size` to keep
  a fixed geometry and avoid rebuilds.
- **No audio** is captured or sent.
- **Plain HTTP only** (by design): LAN traffic/access code are unencrypted; use
  Tailscale on untrusted networks.
- **Server-side CPU/bandwidth is deliberately near-zero while static**, so a static
  second screen only sends a 5 s heartbeat after the primed anchor. While the screen
  is changing, frames flow at up to the capture rate (screen changes only, capped at
  `--fps`).
- **Warm anchor re-building** after the last viewer leaves takes ~180 ms and ~410 KB
  of cache; a client joining during that window waits for the anchor (or, if another
  viewer is already active, gets the rolling live burst / primed forced-key burst on
  the live timeline).
- **Second simultaneous viewer** joining an already-active stream starts from the
  rolling ~0.25 s live burst (or a fresh primed forced-key burst when the cache is not
  valid), so it presents immediately even on a static screen; a very slow link must
  download the ~0.25 s burst (~450 KB at default quality) before playback begins.
- **H.264 encoder:** standard real-time mode was chosen over low-latency mode to avoid
  keyframe drops; at 41 fps active cursor tests it averaged ~1.2 Mb/s at 2388×1668.
  Auto-fit caps the backing store at the H.264 level-5.1 macroblock budget for the
  configured fps (~4.2 MP at 60 fps, ~8.4 MP at 30 fps) and 4096 px per side, so very
  large Retina panels are uniformly downscaled at 60 fps; `--fps 30` allows larger
  native-size panels (e.g. 1366×1024 @2). If a browser cannot decode the negotiated
  H.264 level (`avc1.640033`), the page shows a "Cannot play video" message; try
  `--fps 30` (lower H.264 level).
- **Log across refits:** a normal launch truncates `/tmp/secondscreen.log`; auto-fit
  re-execs set `SECONDSCREEN_LOG_APPEND=1` internally so the geometry transitions from
  the same process stay in the log.
- **MAC/IP changes:** links are computed at startup; restart if your LAN IP changes.
- **Sleep:** power assertions keep the Mac awake while an active viewer is connected;
  passive preloaded pages alone do not prevent idle display sleep. If the display
  sleeps, capture restarts automatically on wake.
- **Ad-hoc signed:** no notarization; the locally built app opens normally on the Mac
  that built it. Gatekeeper may complain if copied to another Mac.
- **Tested on macOS 15.1.1 (Sequoia), Apple M2.** macOS 14+ is targeted. The physical
  iPad was not attached for the final automated runs; Safari on macOS (same WebKit/MSE
  path) and headless Edge were used, plus the legacy v1 page compatibility test.

## Acknowledgements

The fMP4 box layout and general "virtual display → ScreenCaptureKit → VideoToolbox →
fMP4 over WebSocket → MSE" architecture follow the MIT-licensed
[WebScreen](https://github.com/herrlolstick/WebScreen) and
[ShareScreen](https://github.com/OzanOral/ShareScreen) projects, with the v2
optimizations (primed warm anchors, passive prewarming, sparse idle streaming, token
ordering, IPv4 listeners, power assertions, and the benchmark suite) and v2.1 auto-fit
(panel geometry reporting, aspect-preserving sanitizer, display-identity hashing, and
same-PID re-exec) written for this Mac.
