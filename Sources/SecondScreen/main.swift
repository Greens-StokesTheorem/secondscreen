import Foundation
import CoreGraphics
import Darwin
import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())
var config = Config.parse(arguments, conditions: .current)
if config.showHelp {
    print(Config.usage)
    exit(0)
}

// The default (non-explicit) code is generated once and saved so tablets that
// remembered it keep working after the Mac app relaunches.
if config.accessCode != nil && !config.accessCodeIsExplicit {
    let stored = AccessCodeStore.loadOrCreate(fallback: config.accessCode ?? "")
    config.accessCode = stored.code
    if stored.saved {
        Log.shared.info("saved new default access code for future launches")
    }
    if let error = stored.error {
        Log.shared.warn("could not save default access code: \(error.localizedDescription); using it for this launch only")
    }
}

Log.shared.info("SecondScreen starting (pid \(getpid()))")
if let code = config.accessCode {
    Log.shared.info("access code: \(code)")
} else {
    Log.shared.warn("access code disabled (--no-token): anyone on your network can view this display")
}
if let reason = config.fpsCapReason {
    Log.shared.info("low-impact cap: \(config.fps) fps (requested \(config.requestedFps)) — \(reason)")
}

// Absolute path used when auto-fit re-execs the process at a new geometry.
let executablePath: String = {
    if let path = Bundle.main.executablePath, FileManager.default.isExecutableFile(atPath: path) {
        return path
    }
    return URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
}()
let geometryCoordinator = GeometryCoordinator(current: config.geometry, fps: config.fps,
                                               autoSize: config.autoSize, streamScale: config.streamScale,
                                               passiveAutoFitUsed: config.passiveAutoFitUsed)

// Startup order is tuned for latency:
//   1. listeners first (HTTP page/health answers almost immediately),
//   2. encoder session creation in the background on the encode queue,
//   3. virtual display attach on the main thread (overlaps encoder setup),
//   4. capture starts before any address probing or UI work,
//   5. parallel 80 ms reachability probes and menu-bar construction while capture warms.
let hub = StreamHub(config: config, page: WebPage.html(
    wsPort: config.wsPort,
    name: config.displayName,
    codeRequired: config.accessCode != nil,
    numericCode: config.accessCode?.allSatisfy { $0.isNumber } ?? false
))
let pipeline = StreamPipeline(config: config)
let uiRelay = UIRelay()

pipeline.onInit = { packet in hub.handleInit(packet) }
pipeline.onCache = { initPacket, frames, fps in
    hub.handleCache(initPacket: initPacket, frames: frames, fps: fps)
}
pipeline.onFrame = { packet, isKey in hub.handleFrame(packet, isKey: isKey) }
pipeline.onCacheInvalidated = { hub.invalidateCache(reason: "frame rate change") }
hub.onKeyframeRequest = { pipeline.requestKeyframe() }
hub.onGeometryCheck = { width, height, dpr, passive in
    geometryCoordinator.check(width: width, height: height, dpr: dpr, passive: passive)
}
hub.onClientCountChanged = { count in
    pipeline.setClientCount(count)
    uiRelay.clientCount(count)
}

do {
    try hub.start()
} catch {
    Log.shared.error("server failed: \(error.localizedDescription)")
    exit(1)
}
pipeline.start()

let display = VirtualDisplay(config: config)
let displayID: CGDirectDisplayID
do {
    displayID = try display.start()
} catch {
    Log.shared.error("virtual display failed: \(error.localizedDescription)")
    hub.stop()
    pipeline.stop()
    exit(1)
}

let capture = CaptureEngine(config: config)
capture.onFrame = { pixelBuffer in pipeline.submit(pixelBuffer) }
capture.onStop = { error in
    if let error { Log.shared.warn("capture ended: \(error.localizedDescription)") }
}
// Background coalescing sync for capture-stream + virtual-display rate updates.
// Main-thread in-process toggles only update config/pipeline/hub/menu immediately
// and hand the slower CG/SCStream work to this worker.
let rateSync = FrameRateSync(capture: capture, display: display)

// Screen Recording permission helpers. Never hammer ScreenCaptureKit/TCC while
// permission is missing: every SCShareableContent call can re-trigger the macOS
// "record this computer's screen and audio" alert. macOS also ties Screen Recording
// permission to the app's code signature, so rebuilding an ad-hoc signed app can
// leave the existing System Settings toggle stale (looks enabled, still denied).
func isScreenCapturePermissionError(_ error: Error) -> Bool {
    let ns = error as NSError
    let domain = ns.domain.lowercased()
    if domain.contains("screencapturekit") && ns.code == -3801 { return true } // SCStreamErrorUserDeclined
    let message = ns.localizedDescription.lowercased()
    return message.contains("declined tcc") || message.contains("tcc")
}

func logScreenCapturePermissionGuidance() {
    Log.shared.error("Screen Recording permission is not active for this build of SecondScreen.")
    Log.shared.warn("macOS ties Screen Recording permission to the app's code signature, so rebuilding the app can leave the existing System Settings toggle stale. " +
                    "Open System Settings → Privacy & Security → Screen Recording, switch SecondScreen off and on " +
                    "(or remove it and add /Applications/SecondScreen.app), then relaunch SecondScreen.")
    Log.shared.warn("Capture is paused without retrying ScreenCaptureKit, so macOS will not repeat permission alerts from this launch.")
}

// Capture needs Screen Recording permission. Keep retrying quietly so the app starts
// streaming as soon as the user grants it (and across a display restart or wake).
// Launched right after the virtual display attaches so it overlaps address probing
// and menu-bar setup.
let captureTask = Task.detached(priority: .userInitiated) {
    var lastError = ""
    var requestedPermission = false
    var waitingForPermission = false
    while !Task.isCancelled {
        // Gate ScreenCaptureKit behind the cheap preflight check (no TCC prompt).
        if !CGPreflightScreenCaptureAccess() {
            if !requestedPermission {
                requestedPermission = true
                _ = CGRequestScreenCaptureAccess() // at most one system prompt per launch
            }
            if !CGPreflightScreenCaptureAccess() {
                if !waitingForPermission {
                    waitingForPermission = true
                    logScreenCapturePermissionGuidance()
                }
                // Poll only the read-only preflight flag; no ScreenCaptureKit calls and
                // therefore no repeated macOS permission alerts.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
        }
        do {
            try await capture.start(displayID: displayID)
            lastError = ""
            waitingForPermission = false
            Log.shared.info("capture running")
            while capture.isRunning && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if Task.isCancelled { break }
            Log.shared.warn("capture stopped; restarting in 1 s…")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        } catch {
            let nsError = error as NSError
            let text = "\(error.localizedDescription) [\(nsError.domain) \(nsError.code)]"
            if isScreenCapturePermissionError(error) {
                if !waitingForPermission {
                    waitingForPermission = true
                    logScreenCapturePermissionGuidance()
                }
                // Do not call ScreenCaptureKit again while TCC denies capture. Only
                // resume automatically if preflight was denied and later flips true;
                // if preflight claims granted but SCK still declines, wait for relaunch.
                if CGPreflightScreenCaptureAccess() {
                    Log.shared.warn("Screen Recording preflight looks granted, but ScreenCaptureKit still declined (\(text)); waiting for relaunch.")
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                    break
                }
                while !Task.isCancelled && !CGPreflightScreenCaptureAccess() {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                if Task.isCancelled { break }
                Log.shared.info("Screen Recording permission now appears granted; retrying capture once")
                continue
            }
            if text != lastError {
                lastError = text
                Log.shared.error("capture not ready: \(text)")
                Log.shared.warn("If this is a permissions error, allow SecondScreen in " +
                                "System Settings → Privacy & Security → Screen Recording. " +
                                "The stream starts automatically once the grant is effective " +
                                "(relaunch the app if macOS requires it).")
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}

// Fast parallel probes; capture is already starting/running while this waits ≤80 ms.
let addresses = NetInfo.reachableAddresses(port: config.httpPort, timeoutMS: 80)
let codeHint = config.accessCode.map { " and enter access code \($0)" } ?? ""
Log.shared.info("Open one of these on the tablet (Safari/Chrome)\(codeHint):")
if addresses.isEmpty {
    Log.shared.info("  http://<mac-ip>:\(config.httpPort)/")
}
for address in addresses {
    Log.shared.info("  \(address.label) [\(address.interface)]: http://\(address.ip):\(config.httpPort)/")
}
if config.accessCode != nil {
    Log.shared.info("The page asks for the code on first open; old ?k=… links still work too.")
}
Log.shared.info("Virtual display \"\(config.displayName)\": \(config.pointWidth)x\(config.pointHeight) pt @\(config.scale)x = " +
                "\(config.pixelWidth)x\(config.pixelHeight) px, \(config.fps) fps, target \(config.streamBitrate / 1_000_000) Mb/s")
if config.streamScale < 1 {
    Log.shared.info("Stream scaled: \(config.streamDescription) from \(config.pixelWidth)x\(config.pixelHeight) display pixels")
}
Log.shared.info("Log file: \(Log.path) — press Ctrl-C to quit")

// Graceful shutdown: releases the virtual display and ports promptly.
let shutdown: () -> Void = {
    Log.shared.info("shutting down…")
    rateSync.stop()
    captureTask.cancel()
    hub.stop()
    pipeline.stop()
    display.stop()
    Log.shared.info("stopped")
    exit(0)
}

// Restart arguments are rebuilt from the full current configuration so auto-fit,
// low-impact toggles and adaptive fps changes all survive a clean re-exec.
let makeRestartArguments: (Config) -> [String] = { cfg in
    var args: [String] = [executablePath]
    // Pass the canonical (pre-sanitize) geometry so the new process re-sanitizes it
    // for whatever effective fps its runtime conditions resolve to.
    args += ["--width", String(cfg.sourcePointWidth),
             "--height", String(cfg.sourcePointHeight),
             "--scale", String(cfg.sourceScale),
             "--fps", String(cfg.requestedFps),
             "--bitrate", String(cfg.bitrate),
             "--stream-scale", String(cfg.streamScale),
             "--http-port", String(cfg.httpPort),
             "--ws-port", String(cfg.wsPort),
             "--name", cfg.displayName]
    if let code = cfg.accessCode {
        args += ["--access-code", code]
    } else {
        args += ["--no-token"]
    }
    if !cfg.arrangeRightOfMain { args += ["--no-arrange"] }
    if !cfg.showsCursor { args += ["--no-cursor"] }
    args += [cfg.autoSize ? "--auto-size" : "--no-auto-size"]
    args += [cfg.lowImpact ? "--low-impact" : "--no-low-impact"]
    args += [cfg.autoLowImpact ? "--auto-low-impact" : "--no-auto-low-impact"]
    args += ["--codec", cfg.codecMode.rawValue]
    if cfg.passiveAutoFitUsed { args += ["--passive-auto-fit-used"] }
    if cfg.verbose { args += ["--verbose"] }
    return args
}

// Clean re-exec: stop capture, the streaming hub, encoder and virtual display,
// then exec the same binary with the new configuration. Re-exec keeps the PID,
// executable identity and Screen Recording grant; clients auto-reconnect.
var restartInProgress = false
let restartProcess: (Config, String) -> Void = { newConfig, reason in
    guard !restartInProgress else { return }
    restartInProgress = true
    rateSync.stop()
    Log.shared.info("reconfiguring (\(reason)) → \(newConfig.pointWidth)x\(newConfig.pointHeight) pt " +
                    "@\(newConfig.scale)x, \(newConfig.fps) fps…")
    captureTask.cancel()
    hub.stop()
    pipeline.stop()
    let args = makeRestartArguments(newConfig)

    Task {
        await capture.stop()
        display.stop()
        // Keep the log across the exec so reconfigurations stay inspectable.
        setenv("SECONDSCREEN_LOG_APPEND", "1", 1)
        let cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) } + [nil]
        _ = cArgs.withUnsafeBufferPointer { buffer in
            execv(executablePath, buffer.baseAddress)
        }
        Log.shared.error("execv failed: \(String(cString: strerror(errno)))")
        exit(127)
    }
}

// Auto-fit reconfiguration: a sole viewer's panel size differs from the running
// display. The new process recomputes fps capping and sanitizes geometry for its
// active conditions.
geometryCoordinator.onRestart = { geometry, request, passiveAutoFitUsed in
    var newConfig = config
    newConfig.applyRequestedGeometry(request)
    newConfig.passiveAutoFitUsed = passiveAutoFitUsed
    restartProcess(newConfig, "auto-fit to \(geometry.description)")
}

// MARK: - In-process same-geometry frame-rate changes

var menuBarController: MenuBarController?

func makeMenuSummary(_ cfg: Config) -> String {
    let streamNote = cfg.streamScale < 1 ? " · stream \(String(format: "%.2g", cfg.streamScale))×" : ""
    return "\(cfg.pointWidth)×\(cfg.pointHeight) @\(cfg.scale)x · \(cfg.fps) fps · " +
           "\(cfg.streamBitrate / 1_000_000) Mb/s\(streamNote) · \(cfg.effectiveVideoCodec.displayName)"
}

func updateMenuSummary() {
    menuBarController?.updateSummary(makeMenuSummary(config), lowImpact: config.lowImpact)
}

/// True when only the effective frame rate changed: sanitized geometry, codec,
/// stream dimensions/bitrate and requested fps are all unchanged.
func canApplyFpsInProcess(from old: Config, to new: Config) -> Bool {
    new.fps != old.fps &&
        new.requestedFps == old.requestedFps &&
        new.geometry == old.geometry &&
        new.effectiveVideoCodec == old.effectiveVideoCodec &&
        new.streamScale == old.streamScale &&
        new.streamPixelWidth == old.streamPixelWidth &&
        new.streamPixelHeight == old.streamPixelHeight &&
        new.streamBitrate == old.streamBitrate
}

/// Applies a same-geometry fps change in place: config, pipeline pacing, server
/// hello/menu update immediately on main (<50 ms target); capture stream interval
/// and virtual-display refresh are scheduled asynchronously/serialized off-main so
/// blocking CGVirtualDisplay.applySettings never delays the user-facing switch.
func applyInProcessFpsChange(to newConfig: Config, reason: String) {
    guard !restartInProgress else { return }
    let oldFPS = config.fps
    let newFPS = newConfig.fps
    guard newFPS != oldFPS else {
        config = newConfig
        updateMenuSummary()
        return
    }

    // Immediate path: no blocking CoreGraphics/ScreenCaptureKit calls here.
    config = newConfig
    if let capReason = newConfig.fpsCapReason {
        Log.shared.info("low-impact cap: \(newConfig.fps) fps (requested \(newConfig.requestedFps)) — \(capReason)")
    } else {
        Log.shared.info("frame rate cap cleared — restoring \(newConfig.fps) fps")
    }
    Log.shared.info("frame rate updated in-process: \(oldFPS) → \(newFPS) fps " +
                    "@\(newConfig.pointWidth)x\(newConfig.pointHeight) pt (display id=\(displayID) unchanged, no reconnect) — \(reason)")
    geometryCoordinator.updateFPS(newFPS)
    pipeline.updateFrameRate(newFPS)
    hub.updateFPS(newFPS)
    updateMenuSummary()

    // Background path: update SCStream config first, then re-apply display refresh.
    // Coalesced so rapid toggles converge to the latest requested fps.
    rateSync.request(newFPS)
}

// Manual low-impact mode from the menu bar: re-resolve effective fps; apply in
// place when only fps changes at the same geometry, otherwise cleanly re-exec.
let handleLowImpactToggle: (Bool) -> Void = { enabled in
    guard !restartInProgress else { return }
    let previous = config
    var newConfig = config
    let changed = newConfig.setLowImpact(enabled, conditions: .current)
    if changed {
        Log.shared.info("low-impact mode \(enabled ? "on" : "off") — effective \(newConfig.fps) fps")
        let reason = "low-impact mode \(enabled ? "on" : "off")"
        if canApplyFpsInProcess(from: previous, to: newConfig) {
            applyInProcessFpsChange(to: newConfig, reason: reason)
        } else {
            config = newConfig
            updateMenuSummary()
            restartProcess(newConfig, reason)
        }
    } else {
        config = newConfig
        Log.shared.info("low-impact mode \(enabled ? "on" : "off") — stays at \(config.fps) fps")
        updateMenuSummary()
    }
}

// Automatic low-impact cap: react to macOS Low Power Mode and thermal pressure
// changes while running; apply in place when only fps changes at the same geometry,
// otherwise restart through the clean re-exec path.
let handleRuntimeConditionsChange: () -> Void = {
    guard !restartInProgress else { return }
    let previous = config
    let previousReason = config.fpsCapReason
    var newConfig = config
    let changed = newConfig.refreshRuntimeFps(conditions: .current)
    if changed {
        let reason = newConfig.fpsCapReason ?? "system conditions changed"
        Log.shared.info("adaptive frame rate → \(newConfig.fps) fps (\(reason))")
        if canApplyFpsInProcess(from: previous, to: newConfig) {
            applyInProcessFpsChange(to: newConfig, reason: "adaptive fps: \(reason)")
        } else {
            config = newConfig
            updateMenuSummary()
            restartProcess(newConfig, "adaptive fps: \(reason)")
        }
    } else {
        config = newConfig
        if newConfig.fpsCapReason != previousReason {
            Log.shared.info("adaptive conditions: \(config.fps) fps (\(newConfig.fpsCapReason ?? "nominal"))")
        }
        if newConfig.fpsCapReason != previousReason || newConfig.lowImpact != previous.lowImpact ||
            newConfig.fps != previous.fps {
            updateMenuSummary()
        }
    }
}
// HEVC -> H.264 fallback in --codec auto mode: a page whose MSE cannot decode the
// HEVC init record sends {"type":"fallback"} and the host restarts with H.264 for
// the rest of this launch lineage (auto-fit/low-impact restarts keep H.264).
hub.onCodecFallback = {
    DispatchQueue.main.async {
        guard !restartInProgress else { return }
        var newConfig = config
        newConfig.codecMode = .h264
        config = newConfig
        Log.shared.info("switching to H.264 after browser codec rejection")
        restartProcess(newConfig, "codec fallback HEVC → H.264")
    }
}
// Test-only signal hooks (enabled with SECONDSCREEN_TEST_HOOKS=1): SIGUSR1 invokes
// the same handler as the menu-bar low-impact toggle; SIGUSR2 invokes the runtime
// condition refresh (using SECONDSCREEN_TEST_CONDITIONS_FILE when set).
var testHookSources: [DispatchSourceSignal] = []
if ProcessInfo.processInfo.environment["SECONDSCREEN_TEST_HOOKS"] == "1" {
    signal(SIGUSR1, SIG_IGN)
    let lowImpactSignal = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    lowImpactSignal.setEventHandler { handleLowImpactToggle(!config.lowImpact) }
    lowImpactSignal.resume()
    testHookSources.append(lowImpactSignal)
    signal(SIGUSR2, SIG_IGN)
    let conditionsSignal = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
    conditionsSignal.setEventHandler { handleRuntimeConditionsChange() }
    conditionsSignal.resume()
    testHookSources.append(conditionsSignal)
}

var conditionObservers: [NSObjectProtocol] = []
if config.autoLowImpact {
    let center = NotificationCenter.default
    conditionObservers.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange,
                                                 object: nil, queue: .main) { _ in
        handleRuntimeConditionsChange()
    })
    conditionObservers.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
                                                 object: nil, queue: .main) { _ in
        handleRuntimeConditionsChange()
    })
}

// Signals: Ctrl-C / SIGTERM / terminal closed.
var signalSources: [DispatchSourceSignal] = []
let signalQueue = DispatchQueue(label: "com.autumn.secondscreen.signal")
for sig in [SIGINT, SIGTERM, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
    source.setEventHandler { shutdown() }
    source.resume()
    signalSources.append(source)
}

// Menu-bar item (links, connected count, log, quit) — created after capture launch.
let useUI = ProcessInfo.processInfo.environment["SECONDSCREEN_NO_UI"] != "1"
var nsApplication: NSApplication?
if useUI {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let links = addresses.map {
        MenuBarController.Link(label: $0.label, url: "http://\($0.ip):\(config.httpPort)/")
    }
    let menuBar = MenuBarController(displayName: config.displayName, summary: makeMenuSummary(config),
                                    accessCode: config.accessCode, links: links,
                                    lowImpact: config.lowImpact,
                                    onLowImpactChanged: handleLowImpactToggle,
                                    onQuit: shutdown)
    menuBarController = menuBar
    uiRelay.attach(menuBar)
    menuBar.setClientCount(hub.activeClientCount())
    nsApplication = app
}

withExtendedLifetime((signalSources, conditionObservers, testHookSources)) {
    if let nsApplication {
        nsApplication.run()
    } else {
        RunLoop.main.run()
    }
}
