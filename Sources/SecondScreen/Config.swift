import Foundation

/// Logical size + backing scale of the virtual display.
struct DisplayGeometry: Equatable {
    var pointWidth: Int
    var pointHeight: Int
    var scale: Int

    var pixelWidth: Int { pointWidth * scale }
    var pixelHeight: Int { pointHeight * scale }

    var description: String {
        "\(pointWidth)×\(pointHeight) pt @\(scale)x (\(pixelWidth)×\(pixelHeight) px)"
    }
}

/// System conditions used to decide the effective (possibly low-impact) frame rate.
/// Injected in tests so Config parsing stays pure and deterministic.
struct RuntimeConditions: Equatable {
    var lowPowerMode: Bool
    var thermalHot: Bool

    init(lowPowerMode: Bool = false, thermalHot: Bool = false) {
        self.lowPowerMode = lowPowerMode
        self.thermalHot = thermalHot
    }

    static let nominal = RuntimeConditions()

    static var current: RuntimeConditions {
        // Test-only hook: a file containing "lowPower" and/or "thermalHot" lets a
        // controlled live test drive runtime condition changes without changing the
        // user's system Low Power Mode / thermal state. Ignored when env is absent.
        if let path = ProcessInfo.processInfo.environment["SECONDSCREEN_TEST_CONDITIONS_FILE"],
           let text = try? String(contentsOfFile: path, encoding: .utf8) {
            let tokens = text.lowercased().split { $0 == " " || $0 == "\n" || $0 == "," }
            return RuntimeConditions(
                lowPowerMode: tokens.contains("lowpower"),
                thermalHot: tokens.contains("thermalhot") || tokens.contains("thermal")
            )
        }
        let state = ProcessInfo.processInfo.thermalState
        return RuntimeConditions(
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalHot: state == .serious || state == .critical
        )
    }
}

struct Config {
    var pointWidth = 1194
    var pointHeight = 834
    var scale = 2
    /// Canonical geometry requested by CLI flags or the latest auto-fit panel report,
    /// before H.264/WindowServer sanitization. Re-sanitized whenever effective fps
    /// changes so 30 fps mode can regain resolution lost to the 60 fps budget.
    var sourcePointWidth = 1194
    var sourcePointHeight = 834
    var sourceScale = 2
    /// Fraction (0.25–1.0) of the display's backing pixels captured and encoded.
    /// 1.0 = full 2x stream; 0.5 = 1x-size stream from a 2x display (4× fewer pixels).
    var streamScale = 1.0
    /// Requested maximum frame rate (from --fps, default 60). `fps` is the effective
    /// rate after the low-impact / Low Power Mode / thermal cap is applied.
    var requestedFps = 60
    var fps = 60
    /// Manual low-impact mode (min(--fps, 30)); toggleable from the menu bar.
    var lowImpact = false
    /// Automatically cap to 30 fps in Low Power Mode or serious/critical thermal state.
    var autoLowImpact = true
    /// Why `fps` was capped below `requestedFps` (for logs), or nil.
    var fpsCapReason: String?
    /// Video codec policy: h264 (default, widest browser compatibility), auto
    /// (HEVC with a page-requested H.264 fallback), or hevc (forced).
    var codecMode: CodecMode = .h264
    var effectiveVideoCodec: VideoCodec { codecMode == .h264 ? .h264 : .hevc }
    var bitrate = 16_000_000
    var httpPort: UInt16 = 8787
    var wsPort: UInt16 = 8788
    var displayName = "SecondScreen"
    /// nil disables the access check (--no-token). Empty never occurs otherwise.
    var accessCode: String?
    /// True when --access-code was supplied on the command line (one-run override;
    /// the default code is loaded from / saved to AccessCodeStore instead).
    var accessCodeIsExplicit = false
    var arrangeRightOfMain = true
    var showsCursor = true
    /// Adopt the tablet's reported panel size/aspect when a sole viewer connects
    /// (and on rotation). --no-auto-size keeps the startup geometry fixed.
    var autoSize = true
    /// One-shot budget for passive (not-yet-active) prewarm auto-fit, persisted across
    /// re-exec via the internal --passive-auto-fit-used flag. Prevents two idle pages
    /// with different panels from ping-ponging full process restarts. Active viewers
    /// (join/activate/rotate) are never blocked by this flag.
    var passiveAutoFitUsed = false
    var verbose = false
    var showHelp = false

    static let usage = """
    SecondScreen — use a tablet's browser as an extended Mac display (plain HTTP).

    USAGE
      SecondScreen [options]

    DISPLAY
      --width <pts>        Starting logical width in points (default 1194, iPad Pro 11" landscape)
      --height <pts>       Starting logical height in points (default 834)
      --scale <1|2>        Starting backing scale; 2 = HiDPI/Retina (default 2)
      --auto-size          Fit the virtual display to the tablet's reported panel
                           (default unless --width/--height/--scale are given)
      --no-auto-size       Keep the --width/--height/--scale geometry fixed
      --fps <24-120>       Maximum frame rate (default 60). Effective rate is capped to
                           min(--fps, 30) by low-impact/Low Power/thermal mode
      --low-impact         Low-impact mode: cap at 30 fps (also a menu-bar toggle)
      --auto-low-impact    Automatically cap to 30 fps in macOS Low Power Mode or
                           serious/critical thermal pressure (default on)
      --no-auto-low-impact Disable the automatic Low Power Mode / thermal cap
      --stream-scale <0.25-1.0>
                           Fraction of the virtual display's backing pixels captured
                           and encoded (default 1.0). 0.5 gives a 1x stream from a 2x
                           display (4× fewer pixels, softer remote text); 0.75 gives
                           1.5x. Target bitrate scales with pixel area; auto-fit's
                           H.264 budget counts stream pixels, so lower scales can fit
                           larger virtual displays at 60 fps.
      --codec <h264|auto|hevc>
                           Video codec (default h264 for widest browser support).
                           auto = HEVC first with automatic H.264 fallback if the
                           page's MSE rejects HEVC; hevc = force HEVC.
      --bitrate <bps>      Video target bitrate in bits/sec (default 16000000)
      --name <text>        Display name shown in Displays settings (default SecondScreen)
      --no-arrange         Do not automatically place the display right of the main one
      --no-cursor          Hide the mouse pointer in the stream

    NETWORK
      --http-port <port>   HTTP viewer port (default 8787)
      --ws-port <port>     WebSocket stream port (default http-port + 1)
      --access-code <code> Require this code (typed on the page, or ?k=code) for this
                           launch; default is a saved random 6-digit code kept
                           across launches in Application Support/SecondScreen
      --no-token           Disable the access code (not recommended on shared Wi-Fi)

    MISC
      --verbose            Log extra diagnostics
      --help               Show this help

    BY DEFAULT the virtual display is rebuilt to match each device that connects (or
    the sole connected device's rotation): browser screen dimensions × devicePixelRatio.
    The fit preserves the device's aspect ratio, scales tiny panels up to a safe
    geometry (short side ≥640 pt, long side ≥800 pt), and stays inside H.264 level 5.1
    limits at the configured fps (≈4.2 MP backing at 60 fps; use --fps 30 for up to
    ≈8.4 MP). Passing any of --width/--height/--scale makes the geometry fixed; add
    --auto-size to keep both an explicit starting geometry and auto-fitting.
    In macOS Low Power Mode or serious/critical thermal pressure the frame rate is
    automatically capped at 30 fps (also saves display/WindowServer and client decode
    work); toggle the manual cap from the menu-bar icon or with --low-impact.

    EXAMPLES
      SecondScreen                          # auto-fit; starts at iPad Pro 11" landscape
      SecondScreen --width 834 --height 1194   # fixed portrait
      SecondScreen --width 834 --height 1194 --auto-size   # start portrait, then auto-fit
      SecondScreen --low-impact              # cap at 30 fps regardless of power state
      SecondScreen --stream-scale 0.5        # 1x-size stream from a 2x display
      SecondScreen --codec auto              # HEVC, fallback to H.264 if rejected
      SecondScreen --bitrate 10000000       # lower bandwidth
    """

    /// Parses CLI arguments and resolves the effective fps from `conditions`
    /// (defaults to `.nominal` so unit tests are deterministic; main passes `.current`).
    static func parse(_ arguments: [String], conditions: RuntimeConditions = .nominal) -> Config {
        var config = Config()
        var index = 0
        var explicitWSPort = false
        var explicitCode = false
        var noToken = false
        var explicitGeometry = false
        var explicitAutoSize: Bool?

        func next(_ flag: String) -> String? {
            index += 1
            guard index < arguments.count else {
                fputs("Missing value for \(flag)\n", stderr)
                return nil
            }
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                config.showHelp = true
            case "--width":
                if let v = next(arg), let n = Int(v) { config.pointWidth = n; explicitGeometry = true }
            case "--height":
                if let v = next(arg), let n = Int(v) { config.pointHeight = n; explicitGeometry = true }
            case "--scale":
                if let v = next(arg), let n = Int(v) { config.scale = n; explicitGeometry = true }
            case "--fps":
                if let v = next(arg), let n = Int(v) { config.requestedFps = n }
            case "--low-impact":
                config.lowImpact = true
            case "--no-low-impact":
                config.lowImpact = false
            case "--auto-low-impact":
                config.autoLowImpact = true
            case "--no-auto-low-impact":
                config.autoLowImpact = false
            case "--stream-scale":
                if let v = next(arg), let n = Double(v), n.isFinite {
                    config.streamScale = Swift.min(1.0, Swift.max(0.25, n))
                }
            case "--codec":
                if let v = next(arg) {
                    if let mode = CodecMode(rawValue: v.lowercased()) {
                        config.codecMode = mode
                    } else {
                        fputs("--codec must be h264, auto, or hevc\n", stderr)
                        config.showHelp = true
                    }
                }
            case "--bitrate":
                if let v = next(arg), let n = Int(v) { config.bitrate = n }
            case "--http-port":
                if let v = next(arg), let n = UInt16(v) { config.httpPort = n }
            case "--ws-port":
                if let v = next(arg), let n = UInt16(v) { config.wsPort = n; explicitWSPort = true }
            case "--name":
                if let v = next(arg) { config.displayName = v }
            case "--access-code":
                if let v = next(arg) { config.accessCode = v; explicitCode = true; config.accessCodeIsExplicit = true }
            case "--no-token":
                noToken = true
            case "--no-arrange":
                config.arrangeRightOfMain = false
            case "--no-cursor":
                config.showsCursor = false
            case "--auto-size":
                explicitAutoSize = true
            case "--no-auto-size":
                explicitAutoSize = false
            case "--passive-auto-fit-used":
                // Internal restart flag (not advertised in --help): the launch lineage
                // already spent its one passive auto-fit re-exec.
                config.passiveAutoFitUsed = true
            case "--verbose":
                config.verbose = true
            default:
                fputs("Unknown option: \(arg)\n", stderr)
                config.showHelp = true
            }
            index += 1
        }

        if config.showHelp { return config }

        // Explicit --width/--height/--scale keep the display fixed unless --auto-size is
        // also given; a plain launch auto-fits to each device's reported panel.
        if let explicitAutoSize {
            config.autoSize = explicitAutoSize
        } else if explicitGeometry {
            config.autoSize = false
        }

        config.sourcePointWidth = config.pointWidth
        config.sourcePointHeight = config.pointHeight
        config.sourceScale = config.scale
        config.requestedFps = Swift.min(120, Swift.max(24, config.requestedFps))
        config.bitrate = Swift.min(80_000_000, Swift.max(1_000_000, config.bitrate))
        config.refreshFps(conditions: conditions)

        // Sanitize geometry using the effective fps while preserving the requested
        // aspect ratio as far as H.264 hardware/level and WindowServer limits allow.
        let geometry = Self.sanitize(pointWidth: config.sourcePointWidth,
                                      pointHeight: config.sourcePointHeight,
                                      scale: config.sourceScale,
                                      fps: config.fps,
                                      streamScale: config.streamScale)
        config.pointWidth = geometry.pointWidth
        config.pointHeight = geometry.pointHeight
        config.scale = geometry.scale

        if !explicitWSPort {
            config.wsPort = config.httpPort &+ 1
        }
        if config.wsPort == config.httpPort {
            fputs("--http-port and --ws-port must differ\n", stderr)
            config.wsPort = config.httpPort &+ 1
        }

        if noToken {
            config.accessCode = nil
        } else if !explicitCode {
            config.accessCode = String(format: "%06d", Int.random(in: 0...999_999))
        } else if let code = config.accessCode, code.count < 4 {
            fputs("--access-code must be at least 4 characters\n", stderr)
            config.accessCode = String(format: "%06d", Int.random(in: 0...999_999))
        }

        return config
    }

    var pixelWidth: Int { pointWidth * scale }
    var pixelHeight: Int { pointHeight * scale }
    var geometry: DisplayGeometry { DisplayGeometry(pointWidth: pointWidth, pointHeight: pointHeight, scale: scale) }

    /// Even stream dimension for a backing-pixel count at the requested stream scale.
    /// Small rounding can differ from the exact ratio by <0.1%; capture stretches the
    /// last fraction of a percent to fill the encoder frame.
    static func streamDimension(_ displayPixels: Int, streamScale: Double) -> Int {
        let scale = Swift.min(1.0, Swift.max(0.25, streamScale.isFinite ? streamScale : 1.0))
        let display = Swift.max(2, displayPixels)
        let raw = Double(display) * scale
        let even = Swift.max(2, 2 * Int((raw / 2.0).rounded()))
        return Swift.min(display, even)
    }

    var streamPixelWidth: Int { Self.streamDimension(pixelWidth, streamScale: streamScale) }
    var streamPixelHeight: Int { Self.streamDimension(pixelHeight, streamScale: streamScale) }

    /// H.264 target scaled by the stream's pixel area (min 1 Mb/s). At 0.5 scale the
    /// stream has 1/4 the pixels, so a 16 Mb/s setting targets 4 Mb/s.
    var streamBitrate: Int {
        let factor = streamScale * streamScale
        return Swift.max(1_000_000, Int((Double(bitrate) * factor).rounded()))
    }

    mutating func applyGeometry(_ geometry: DisplayGeometry) {
        pointWidth = geometry.pointWidth
        pointHeight = geometry.pointHeight
        scale = geometry.scale
    }

    var streamDescription: String {
        "\(streamPixelWidth)×\(streamPixelHeight) px @ \(String(format: "%.2g", streamScale))× " +
        "(target \(streamBitrate / 1_000_000) Mb/s)"
    }

    /// Replaces the canonical requested geometry (e.g. from an auto-fit client
    /// panel report) and sanitizes it for the current effective fps.
    mutating func applyRequestedGeometry(_ requested: DisplayGeometry) {
        sourcePointWidth = requested.pointWidth
        sourcePointHeight = requested.pointHeight
        sourceScale = requested.scale
        applyGeometry(Self.sanitize(pointWidth: sourcePointWidth, pointHeight: sourcePointHeight,
                                    scale: sourceScale, fps: fps, streamScale: streamScale))
    }

    /// Re-sanitizes the canonical requested geometry for the current effective fps.
    mutating func resanitizeForEffectiveFps() {
        applyGeometry(Self.sanitize(pointWidth: sourcePointWidth, pointHeight: sourcePointHeight,
                                    scale: sourceScale, fps: fps, streamScale: streamScale))
    }

    // MARK: - Adaptive low-impact frame rate

    struct FpsResolution: Equatable {
        let fps: Int
        let reason: String?
    }

    /// Effective rate is min(requested, 30) while any cap is active. `--no-low-impact`
    /// only disables the manual toggle state; automatic caps are controlled separately
    /// by `autoLowImpact` so the manual toggle keeps working in every configuration.
    static func resolveFps(requestedFps: Int, lowImpact: Bool, autoLowImpact: Bool,
                           conditions: RuntimeConditions) -> FpsResolution {
        let requested = Swift.min(120, Swift.max(24, requestedFps))
        var reason: String?
        if lowImpact {
            reason = "low-impact mode"
        } else if autoLowImpact && conditions.lowPowerMode {
            reason = "Low Power Mode"
        } else if autoLowImpact && conditions.thermalHot {
            reason = "thermal pressure"
        }
        guard let reason else { return FpsResolution(fps: requested, reason: nil) }
        let capped = Swift.min(requested, 30)
        return FpsResolution(fps: capped, reason: capped < requested ? reason : nil)
    }

    /// Recomputes `fps`/`fpsCapReason` without touching geometry.
    mutating func refreshFps(conditions: RuntimeConditions) {
        let resolved = Self.resolveFps(
            requestedFps: requestedFps,
            lowImpact: lowImpact,
            autoLowImpact: autoLowImpact,
            conditions: conditions
        )
        fps = resolved.fps
        fpsCapReason = resolved.reason
    }

    /// Re-resolves fps and re-sanitizes the current geometry for the effective fps.
    /// Returns true when effective fps or geometry changed (needs a display/encoder
    /// rebuild/re-exec). Used by runtime Low Power/thermal notifications.
    mutating func refreshRuntimeFps(conditions: RuntimeConditions) -> Bool {
        let previousFps = fps
        let previousGeometry = geometry
        refreshFps(conditions: conditions)
        if fps != previousFps {
            resanitizeForEffectiveFps()
        }
        return fps != previousFps || geometry != previousGeometry
    }

    /// Applies the menu-bar low-impact toggle, re-resolving fps and sanitizing the
    /// canonical requested geometry. Returns true when the running display/encoder
    /// must be rebuilt.
    mutating func setLowImpact(_ enabled: Bool, conditions: RuntimeConditions) -> Bool {
        let previousFps = fps
        let previousGeometry = geometry
        lowImpact = enabled
        refreshFps(conditions: conditions)
        if fps != previousFps {
            resanitizeForEffectiveFps()
        }
        return fps != previousFps || geometry != previousGeometry
    }

    // MARK: - Geometry sanitizing / client fitting

    /// Uniformly scales a requested logical size so it:
    /// - preserves the requested aspect ratio,
    /// - uses a 1x or 2x backing store with even logical dimensions,
    /// - keeps backing sides ≤ 4096 px (hardware encoder limit),
    /// - stays inside an H.264 level-5.1-safe macroblock budget for `fps`
    ///   (≈4.19 MP at 60 fps, ≈8.39 MP at 30 fps),
    /// - has a short side of at least 640 pt and a long side of at least 800 pt
    ///   (scaled up uniformly if smaller). WindowServer does not reliably attach
    ///   virtual display HiDPI modes at or below 480 pt on the short side: e.g.
    ///   480×1056@2 came up at 960×2112 @1x (forcing the HiDPI mode returned
    ///   status 1001), and 640×480/720×480/768×576/800×300 also failed. 640×(various
    ///   long sides), 800×600, 800×480, 640×800 and 640×960 all attach as 2x.
    ///   Small panels are therefore upscaled to a safe geometry; capture also accepts
    ///   a 1x fallback whose pixel dimensions match the requested backing store.
    static func sanitize(pointWidth rawWidth: Int, pointHeight rawHeight: Int, scale rawScale: Int,
                         fps: Int, streamScale: Double = 1.0) -> DisplayGeometry {
        let scale = rawScale >= 2 ? 2 : 1
        let effectiveStreamScale = Swift.min(1.0, Swift.max(0.25, streamScale.isFinite ? streamScale : 1.0))
        let fpsClamped = Swift.min(120, Swift.max(24, fps))
        let w = Double(Swift.max(2, rawWidth))
        let h = Double(Swift.max(2, rawHeight))

        let maxSidePixels = 4096.0
        // H.264 level 5.1: MaxFS 36864 macroblocks, MaxMBPS 983040 MB/s.
        let maxMBsPerFrame = Swift.min(36864.0, floor(983_040.0 / Double(fpsClamped)))

        func dimensions(_ f: Double) -> (Int, Int) {
            var pw = Int((w * f).rounded(.down))
            var ph = Int((h * f).rounded(.down))
            pw -= pw % 2
            ph -= ph % 2
            return (Swift.max(2, pw), Swift.max(2, ph))
        }
        func isValid(_ f: Double) -> Bool {
            let (pw, ph) = dimensions(f)
            let pxW = pw * scale
            let pxH = ph * scale
            // Backing display side cap stays conservative for WindowServer; the H.264
            // macroblock budget is evaluated on the actual captured/encoded stream.
            guard Double(pxW) <= maxSidePixels, Double(pxH) <= maxSidePixels else { return false }
            let sw = Self.streamDimension(pxW, streamScale: effectiveStreamScale)
            let sh = Self.streamDimension(pxH, streamScale: effectiveStreamScale)
            let mbW = (sw + 15) / 16
            let mbH = (sh + 15) / 16
            return Double(mbW * mbH) <= maxMBsPerFrame
        }

        // Small panels are scaled up uniformly so the virtual display has a short
        // side ≥ 640 pt and a long side ≥ 800 pt; large panels are scaled down
        // uniformly until they fit the side/macroblock limits while preserving
        // aspect ratio.
        let longSide = Swift.max(w, h)
        let shortSide = Swift.min(w, h)
        let minF = Swift.max(1.0, 800.0 / longSide, 640.0 / shortSide)
        let chosenF: Double
        if isValid(minF) {
            chosenF = minF
        } else {
            var lo = 0.02
            var hi = Swift.max(1.0, minF)
            for _ in 0..<48 {
                let mid = (lo + hi) / 2
                if isValid(mid) { lo = mid } else { hi = mid }
            }
            chosenF = lo
        }
        let (pw, ph) = dimensions(chosenF)
        return DisplayGeometry(pointWidth: pw, pointHeight: ph, scale: scale)
    }

    /// Raw client-requested geometry (before sanitization) from browser panel size
    /// in CSS pixels + devicePixelRatio. 2x backing for Retina-class devices, else 1x.
    static func clientRequest(screenWidth: Int, screenHeight: Int, dpr: Double) -> DisplayGeometry? {
        guard screenWidth >= 200, screenHeight >= 200,
              screenWidth <= 20_000, screenHeight <= 20_000,
              dpr.isFinite, dpr >= 0.5, dpr <= 4.0 else { return nil }
        let scale = dpr >= 1.4 ? 2 : 1
        return DisplayGeometry(pointWidth: screenWidth, pointHeight: screenHeight, scale: scale)
    }

    /// Derives a sanitized display geometry from browser-reported panel size (CSS
    /// pixels) and devicePixelRatio at the given fps.
    static func fromClient(screenWidth: Int, screenHeight: Int, dpr: Double, fps: Int,
                           streamScale: Double = 1.0) -> DisplayGeometry? {
        guard let request = clientRequest(screenWidth: screenWidth, screenHeight: screenHeight, dpr: dpr) else {
            return nil
        }
        return sanitize(pointWidth: request.pointWidth, pointHeight: request.pointHeight,
                        scale: request.scale, fps: fps, streamScale: streamScale)
    }
}
