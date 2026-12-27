import Foundation
import Darwin

/// Pure-logic tests for Config parsing and geometry sanitizing. Compiled together
/// with Sources/SecondScreen/Config.swift (no app launch, no virtual display):
///   scripts/test-config.sh
@main
struct ConfigTests {
    static var passed = 0
    static var failed = 0

    static func expect(_ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
        if condition {
            passed += 1
        } else {
            failed += 1
            let extra = detail()
            print("FAIL: \(name)\(extra.isEmpty ? "" : " — \(extra)")")
        }
    }

    static func expectGeometry(_ got: DisplayGeometry, _ w: Int, _ h: Int, _ scale: Int, _ name: String) {
        expect(got.pointWidth == w && got.pointHeight == h && got.scale == scale, name,
               "got \(got.description), want \(w)×\(h) pt @\(scale)x")
    }

    static func expectSanitize(_ w: Int, _ h: Int, _ scale: Int, _ fps: Int,
                               _ ew: Int, _ eh: Int, _ es: Int, _ name: String? = nil) {
        let got = Config.sanitize(pointWidth: w, pointHeight: h, scale: scale, fps: fps)
        expectGeometry(got, ew, eh, es, name ?? "sanitize \(w)x\(h)@\(scale) @\(fps)fps")
    }

    static func main() {
        // MARK: Sanitizer: known device panels and thresholds

        // Default / benchmark geometry (1194x834@2) fits level 5.1 at 60 fps exactly.
        expectSanitize(1194, 834, 2, 60, 1194, 834, 2)
        expectSanitize(834, 1194, 2, 60, 834, 1194, 2)

        // H.264 level 5.1 macroblock budget (16384 MB/frame at 60 fps):
        // 1389x842@2 (2778x1684 = 174x106 = 18444 MB) downscales to 1308x792@2.
        expectSanitize(1389, 842, 2, 60, 1308, 792, 2)
        // 1366x1024@2 (2732x2048 = 171x128 = 21888 MB) at 60 fps -> 1176x882@2.
        expectSanitize(1366, 1024, 2, 60, 1176, 882, 2)
        // At 30 fps the budget doubles to 32768 MB/frame, so the same panel fits natively.
        expectSanitize(1366, 1024, 2, 30, 1366, 1024, 2)

        // 1x panels stay 1x when they already fit.
        expectSanitize(1920, 1080, 1, 60, 1920, 1080, 1)
        expectSanitize(1389, 842, 1, 60, 1388, 842, 1)   // odd width rounded down to even

        // WindowServer-safe minimum: short side >= 640 pt, long side >= 800 pt.
        // 480x1056@2 came up at 960x2112 @1x on macOS 15.1.1 and failed capture;
        // 640x1408@2 / 640x1384@2 / 640x854@2 / 852x640@1 all attach correctly.
        expectSanitize(640, 480, 1, 60, 852, 640, 1)
        expectSanitize(320, 240, 1, 60, 852, 640, 1)
        expectSanitize(320, 240, 2, 60, 852, 640, 2)     // 1704x1280 backing
        expectSanitize(720, 480, 1, 60, 960, 640, 1)
        expectSanitize(100, 50, 1, 60, 1280, 640, 1)
        expectSanitize(640, 800, 1, 60, 640, 800, 1)     // already short 640 / long 800
        expectSanitize(640, 960, 2, 60, 640, 960, 2)

        // Phone-sized panels scale uniformly to satisfy both minimums.
        expectSanitize(390, 844, 2, 60, 640, 1384, 2)
        expectSanitize(844, 390, 2, 60, 1384, 640, 2)
        // Real tablet report from the field: CSS 384x845 @3.28x -> 640x1408@2
        // (previously 480x1056@2, which WindowServer attached at 1x and stalled capture).
        expectSanitize(384, 845, 2, 60, 640, 1408, 2, "real tablet 384x845 panel")

        // Real iPad report seen in the field: raw screen.width/height 970x1389 @2
        // while the viewport/orientation was landscape 1389x842. Both orientations
        // sanitize consistently at 60 fps (same 1224x856 / 856x1224 backing budget).
        expectSanitize(1389, 970, 2, 60, 1224, 856, 2, "landscape-oriented 970x1389 panel @60")
        expectSanitize(970, 1389, 2, 60, 856, 1224, 2, "portrait-oriented 970x1389 panel @60")
        expectSanitize(1389, 970, 2, 30, 1388, 970, 2, "landscape-oriented 970x1389 panel @30")

        // Scale normalization: scale values >= 2 become 2x, anything else 1x.
        expectSanitize(800, 600, 3, 60, 852, 640, 2)
        expectSanitize(800, 600, 0, 60, 852, 640, 1)

        // Odd logical dimensions always come out even and within the side/budget caps.
        let odd = Config.sanitize(pointWidth: 1001, pointHeight: 667, scale: 1, fps: 60)
        expect(odd.pointWidth % 2 == 0 && odd.pointHeight % 2 == 0, "odd dims become even", odd.description)

        // MARK: Sanitizer invariants over a sweep of panels

        let sweep: [(Int, Int, Int, Int)] = [
            (1194, 834, 2, 60), (834, 1194, 2, 60), (1366, 1024, 2, 60), (1366, 1024, 2, 30),
            (2732, 2048, 2, 60), (2560, 1440, 2, 60), (3840, 2160, 1, 60), (5120, 2880, 1, 60),
            (1920, 1200, 1, 60), (3000, 2000, 2, 30), (1024, 768, 2, 120), (100, 2000, 1, 60),
            (200, 200, 1, 60), (320, 240, 2, 24), (1180, 820, 2, 60), (1376, 1032, 2, 60),
            (1024, 1366, 2, 60), (1600, 900, 1, 60), (2560, 1600, 2, 30), (3440, 1440, 2, 60),
        ]
        for (w, h, scale, fps) in sweep {
            let got = Config.sanitize(pointWidth: w, pointHeight: h, scale: scale, fps: fps)
            let pxW = got.pixelWidth, pxH = got.pixelHeight
            let mbW = (pxW + 15) / 16, mbH = (pxH + 15) / 16
            let fpsClamped = min(120, max(24, fps))
            let maxMBs = min(36864, Int(floor(983_040.0 / Double(fpsClamped))))
            let label = "invariants \(w)x\(h)@\(scale) @\(fps)fps -> \(got.description)"
            expect(got.scale == 2 || got.scale == 1, "\(label): scale in {1,2}")
            expect(got.pointWidth % 2 == 0 && got.pointHeight % 2 == 0 && got.pointWidth >= 2 && got.pointHeight >= 2,
                   "\(label): positive even logical dims")
            expect(pxW <= 4096 && pxH <= 4096, "\(label): backing sides <= 4096")
            expect(mbW * mbH <= maxMBs, "\(label): mb \(mbW*mbH) <= \(maxMBs)")
            let requestedAspect = Double(w) / Double(h)
            let gotAspect = Double(got.pointWidth) / Double(got.pointHeight)
            // Rounded to even points; relative aspect error should be small for realistic panels.
            let relError = abs(gotAspect - requestedAspect) / requestedAspect
            if max(w, h) >= 48 && max(w, h) <= 6000 && requestedAspect >= 0.3 && requestedAspect <= 3.0 {
                expect(relError < 0.01, "\(label): aspect error \(String(format: "%.3f", relError * 100))%")
            }
        }

        // MARK: fromClient mapping

        let fitCases: [(Int, Int, Double, Int, Int, Int)] = [
            // screenW, screenH, dpr, expectedW, expectedH, expectedScale
            (1194, 834, 2.0, 1194, 834, 2),
            (834, 1194, 2.0, 834, 1194, 2),
            (1389, 842, 2.0, 1308, 792, 2),
            (1920, 1080, 1.0, 1920, 1080, 1),
            (1024, 768, 1.39, 1024, 768, 1),
            (1024, 768, 1.4, 1024, 768, 2),
            (1024, 768, 3.0, 1024, 768, 2),
            (320, 240, 1.0, 852, 640, 1),
            (320, 240, 2.0, 852, 640, 2),
            (384, 845, 3.28, 640, 1408, 2),
            (1389, 970, 2.0, 1224, 856, 2),
        ]
        for (sw, sh, dpr, ew, eh, es) in fitCases {
            let got = Config.fromClient(screenWidth: sw, screenHeight: sh, dpr: dpr, fps: 60)
            expect(got != nil && got!.pointWidth == ew && got!.pointHeight == eh && got!.scale == es,
                   "fromClient \(sw)x\(sh)@\(dpr)x",
                   "got \(got?.description ?? "nil"), want \(ew)×\(eh)@\(es)x")
        }
        let invalidClients: [(Int, Int, Double)] = [
            (199, 1000, 2), (1000, 199, 2), (20001, 1000, 2), (1000, 20001, 2),
            (1000, 1000, 0.49), (1000, 1000, 4.01), (1000, 1000, .nan), (1000, 1000, .infinity),
            (0, 0, 2), (-100, 500, 2),
        ]
        for (sw, sh, dpr) in invalidClients {
            expect(Config.fromClient(screenWidth: sw, screenHeight: sh, dpr: dpr, fps: 60) == nil,
                   "fromClient rejects \(sw)x\(sh)@\(dpr)x")
        }

        // MARK: CLI parsing defaults and flag semantics

        let defaults = Config.parse([])
        expect(defaults.autoSize, "plain launch auto-size on")
        expectGeometry(defaults.geometry, 1194, 834, 2, "default geometry")
        expect(defaults.fps == 60 && defaults.requestedFps == 60 && defaults.bitrate == 16_000_000,
               "default fps/bitrate")
        expect(!defaults.lowImpact && defaults.autoLowImpact && defaults.fpsCapReason == nil,
               "default low-impact flags off, auto cap on")
        expect(defaults.httpPort == 8787 && defaults.wsPort == 8788, "default ports")
        expect(defaults.accessCode?.count == 6 && defaults.accessCode?.allSatisfy { $0.isNumber } == true,
               "default access code is 6 digits")
        expect(defaults.displayName == "SecondScreen" && defaults.arrangeRightOfMain && defaults.showsCursor,
               "default display name/arrange/cursor")
        expect(!defaults.verbose && !defaults.showHelp, "default verbose/help")

        // Explicit geometry implies fixed unless --auto-size accompanies it.
        let fixed = Config.parse(["--width", "834", "--height", "1194"])
        expect(!fixed.autoSize, "explicit geometry fixes auto-size")
        expectGeometry(fixed.geometry, 834, 1194, 2, "explicit portrait geometry")

        let fixedBoth = Config.parse(["--width", "834", "--height", "1194", "--auto-size"])
        expect(fixedBoth.autoSize, "explicit geometry + --auto-size stays auto")
        expectGeometry(fixedBoth.geometry, 834, 1194, 2, "start portrait auto-size geometry")

        let fixedScale = Config.parse(["--scale", "1", "--auto-size"])
        expect(fixedScale.autoSize, "--scale + --auto-size stays auto")
        expectGeometry(fixedScale.geometry, 1194, 834, 1, "scale 1 start geometry")

        expect(!Config.parse(["--no-auto-size"]).autoSize, "--no-auto-size disables auto")
        expect(Config.parse(["--no-auto-size", "--auto-size"]).autoSize, "--auto-size wins when last")
        expect(!Config.parse(["--auto-size", "--no-auto-size"]).autoSize, "--no-auto-size wins when last")
        expect(!Config.parse(["--no-auto-size", "--width", "640", "--height", "480"]).autoSize,
               "--no-auto-size with explicit geometry")

        // Explicit geometry is sanitized at parse time too.
        let tiny = Config.parse(["--width", "640", "--height", "480", "--scale", "1"])
        expectGeometry(tiny.geometry, 852, 640, 1, "explicit tiny geometry sanitized")
        let big60 = Config.parse(["--width", "1366", "--height", "1024"])
        expectGeometry(big60.geometry, 1176, 882, 2, "explicit 1366x1024 @60 sanitized")
        let big30 = Config.parse(["--width", "1366", "--height", "1024", "--fps", "30"])
        expectGeometry(big30.geometry, 1366, 1024, 2, "explicit 1366x1024 @30 native")

        // Restart-style args (as main.swift builds them) preserve auto-size choice.
        let restartAuto = Config.parse(["--width", "834", "--height", "1194", "--scale", "2",
                                        "--fps", "60", "--bitrate", "16000000",
                                        "--http-port", "8787", "--ws-port", "8788",
                                        "--name", "SecondScreen", "--access-code", "123456",
                                        "--no-arrange", "--no-cursor", "--auto-size", "--verbose"])
        expect(restartAuto.autoSize && restartAuto.pointWidth == 834 && restartAuto.pointHeight == 1194 &&
               restartAuto.httpPort == 8787 && restartAuto.wsPort == 8788 && restartAuto.accessCode == "123456" &&
               !restartAuto.arrangeRightOfMain && !restartAuto.showsCursor && restartAuto.verbose,
               "restart args preserve options with auto-size")
        let restartFixed = Config.parse(["--width", "1194", "--height", "834", "--scale", "2",
                                         "--http-port", "8787", "--ws-port", "8788",
                                         "--access-code", "123456", "--no-auto-size"])
        expect(!restartFixed.autoSize && restartFixed.pointWidth == 1194 && restartFixed.pointHeight == 834,
               "restart args preserve fixed auto-size")

        // Ports: default ws = http + 1; explicit preserved; equal ports fall back.
        let httpOnly = Config.parse(["--http-port", "9000"])
        expect(httpOnly.httpPort == 9000 && httpOnly.wsPort == 9001, "ws port defaults to http+1")
        let bothPorts = Config.parse(["--http-port", "9000", "--ws-port", "9001"])
        expect(bothPorts.httpPort == 9000 && bothPorts.wsPort == 9001, "explicit ports preserved")
        let samePorts = Config.parse(["--http-port", "9000", "--ws-port", "9000"])
        expect(samePorts.httpPort == 9000 && samePorts.wsPort == 9001, "equal ports fall back to +1")

        // Access codes.
        expect(!defaults.accessCodeIsExplicit, "default access code is not an explicit override")
        let explicitCode = Config.parse(["--access-code", "maple"])
        expect(explicitCode.accessCode == "maple" && explicitCode.accessCodeIsExplicit,
               "--access-code preserved and marked explicit")
        expect(Config.parse(["--no-token"]).accessCode == nil, "--no-token disables access code")
        expect(Config.parse(["--no-token", "--access-code", "123456"]).accessCode == nil, "--no-token wins")
        let shortCode = Config.parse(["--access-code", "abc"])
        expect(shortCode.accessCode != "abc" && shortCode.accessCode?.count == 6,
               "short access code replaced with 6 digits")

        // Clamps.
        expect(Config.parse(["--fps", "5"]).fps == 24, "fps minimum clamp 24")
        expect(Config.parse(["--fps", "500"]).fps == 120, "fps maximum clamp 120")
        expect(Config.parse(["--fps", "120"]).requestedFps == 120 && Config.parse(["--fps", "120"]).fps == 120,
               "requested and effective fps both 120 nominally")

        // MARK: Adaptive low-impact fps (Low Power / thermal / manual toggle)

        let lowPower = RuntimeConditions(lowPowerMode: true, thermalHot: false)
        let hot = RuntimeConditions(lowPowerMode: false, thermalHot: true)
        let nominal = RuntimeConditions.nominal
        expect(!nominal.lowPowerMode && !nominal.thermalHot, "nominal conditions are quiet")

        let lp = Config.parse([], conditions: lowPower)
        expect(lp.fps == 30 && lp.requestedFps == 60 && lp.fpsCapReason == "Low Power Mode",
               "Low Power Mode caps 60 → 30 fps", "fps=\(lp.fps) reason=\(lp.fpsCapReason ?? "nil")")
        let hp = Config.parse([], conditions: hot)
        expect(hp.fps == 30 && hp.requestedFps == 60 && hp.fpsCapReason == "thermal pressure",
               "serious/critical thermal caps 60 → 30 fps")
        let lpDisabled = Config.parse(["--no-auto-low-impact"], conditions: lowPower)
        expect(lpDisabled.fps == 60 && lpDisabled.fpsCapReason == nil,
               "--no-auto-low-impact keeps 60 fps in Low Power Mode")
        let lpReenabled = Config.parse(["--no-auto-low-impact", "--auto-low-impact"], conditions: lowPower)
        expect(lpReenabled.fps == 30 && lpReenabled.autoLowImpact, "--auto-low-impact re-enables cap")

        let manual = Config.parse(["--low-impact"], conditions: nominal)
        expect(manual.fps == 30 && manual.requestedFps == 60 && manual.lowImpact &&
               manual.fpsCapReason == "low-impact mode",
               "--low-impact caps 60 → 30 nominally")
        let manualOff = Config.parse(["--low-impact", "--no-low-impact"], conditions: nominal)
        expect(manualOff.fps == 60 && !manualOff.lowImpact && manualOff.fpsCapReason == nil,
               "--no-low-impact turns manual mode off")
        let manualInLowPower = Config.parse(["--low-impact", "--no-auto-low-impact"], conditions: lowPower)
        expect(manualInLowPower.fps == 30 && manualInLowPower.lowImpact &&
               manualInLowPower.fpsCapReason == "low-impact mode",
               "manual low-impact works with auto cap disabled")
        let already30 = Config.parse(["--low-impact", "--fps", "30"], conditions: nominal)
        expect(already30.fps == 30 && already30.requestedFps == 30 && already30.fpsCapReason == nil,
               "low-impact with --fps 30 has no cap reason")
        let low24 = Config.parse(["--low-impact", "--fps", "24"], conditions: nominal)
        expect(low24.fps == 24 && low24.fpsCapReason == nil, "low-impact keeps --fps 24 at 24")
        let lp24 = Config.parse(["--fps", "24"], conditions: lowPower)
        expect(lp24.fps == 24 && lp24.fpsCapReason == nil, "Low Power Mode keeps --fps 24 at 24")
        let low120 = Config.parse(["--low-impact", "--fps", "120"], conditions: nominal)
        expect(low120.fps == 30 && low120.requestedFps == 120 && low120.fpsCapReason == "low-impact mode",
               "low-impact caps --fps 120 to 30")

        // Geometry sanitizer uses the effective fps: 1366x1024@2 fits at 30 fps but
        // is downscaled at 60 fps; 1388x970@2 expands at 30 and shrinks at 60.
        let bigLowPower = Config.parse(["--width", "1366", "--height", "1024", "--scale", "2"],
                                       conditions: lowPower)
        expectGeometry(bigLowPower.geometry, 1366, 1024, 2, "1366x1024@2 native under Low Power 30 fps")
        let bigNominal = Config.parse(["--width", "1366", "--height", "1024", "--scale", "2"],
                                      conditions: nominal)
        expectGeometry(bigNominal.geometry, 1176, 882, 2, "1366x1024@2 downscaled at 60 fps")
        let ipadLowPower = Config.parse(["--width", "1388", "--height", "970", "--scale", "2"],
                                        conditions: lowPower)
        expectGeometry(ipadLowPower.geometry, 1388, 970, 2, "1388x970@2 fits at 30 fps")
        let ipadNominal = Config.parse(["--width", "1388", "--height", "970", "--scale", "2"],
                                       conditions: nominal)
        expectGeometry(ipadNominal.geometry, 1224, 856, 2, "1388x970@2 downscaled at 60 fps")

        // Runtime re-resolution: entering/leaving Low Power updates fps + geometry.
        var runtime = Config.parse(["--width", "1388", "--height", "970", "--scale", "2"],
                                   conditions: lowPower)
        expect(runtime.fps == 30 && runtime.geometry.pointWidth == 1388, "runtime starts in Low Power 30 fps")
        let leftLowPower = runtime.refreshRuntimeFps(conditions: nominal)
        expect(leftLowPower && runtime.fps == 60 && runtime.fpsCapReason == nil,
               "leaving Low Power restores 60 fps and requests rebuild")
        expectGeometry(runtime.geometry, 1224, 856, 2, "geometry shrinks to fit 60 fps")
        let enteredLowPower = runtime.refreshRuntimeFps(conditions: lowPower)
        expect(enteredLowPower && runtime.fps == 30 && runtime.fpsCapReason == "Low Power Mode",
               "entering Low Power caps 60 → 30 and requests rebuild")
        expectGeometry(runtime.geometry, 1388, 970, 2, "geometry re-expands at 30 fps")
        let thermalHot = runtime.refreshRuntimeFps(conditions: hot)
        expect(!thermalHot && runtime.fps == 30 && runtime.fpsCapReason == "thermal pressure",
               "thermal change with unchanged 30 fps only updates cap reason")
        let stillHot = runtime.refreshRuntimeFps(conditions: hot)
        expect(!stillHot, "same thermal state does not request repeated rebuilds")

        // Manual menu-bar toggle semantics and change detection.
        var toggled = Config.parse(["--width", "1194", "--height", "834", "--scale", "2"],
                                   conditions: nominal)
        let onChanged = toggled.setLowImpact(true, conditions: nominal)
        expect(onChanged && toggled.fps == 30 && toggled.lowImpact && toggled.requestedFps == 60,
               "menu low-impact on changes fps and requests rebuild")
        let offChanged = toggled.setLowImpact(false, conditions: nominal)
        expect(offChanged && toggled.fps == 60 && !toggled.lowImpact, "menu low-impact off restores 60")
        var capped = Config.parse([], conditions: lowPower)
        let noChange = capped.setLowImpact(true, conditions: lowPower)
        expect(!noChange && capped.fps == 30 && capped.lowImpact && capped.fpsCapReason == "low-impact mode",
               "menu toggle while already capped keeps fps, no needless rebuild")

        // Same-geometry vs geometry-expanding toggles (main routes the former in-process).
        var inplace = Config.parse(["--width", "1194", "--height", "834", "--scale", "2"],
                                   conditions: nominal)
        let inplaceGeometry = inplace.geometry
        let inplaceOn = inplace.setLowImpact(true, conditions: nominal)
        expect(inplaceOn && inplace.fps == 30 && inplace.geometry == inplaceGeometry,
               "1194x834 low-impact on changes only fps (in-process eligible)")
        let inplaceOff = inplace.setLowImpact(false, conditions: nominal)
        expect(inplaceOff && inplace.fps == 60 && inplace.geometry == inplaceGeometry,
               "1194x834 low-impact off changes only fps (in-process eligible)")
        var expanding = Config.parse(["--width", "1366", "--height", "1024", "--scale", "2"],
                                     conditions: nominal)
        let expandingGeometry = expanding.geometry
        let expandingOn = expanding.setLowImpact(true, conditions: nominal)
        expect(expandingOn && expanding.fps == 30 && expanding.geometry != expandingGeometry &&
               expanding.geometry.pointWidth == 1366 && expanding.geometry.pointHeight == 1024,
               "1366x1024 low-impact on expands geometry (must restart)")

        // Restart-style args: requested fps/flags survive parsing and recompute the cap.
        let restartLow = Config.parse(["--width", "1194", "--height", "834", "--scale", "2",
                                       "--fps", "60", "--low-impact", "--auto-low-impact"], conditions: nominal)
        expect(restartLow.fps == 30 && restartLow.requestedFps == 60 && restartLow.lowImpact,
               "restart args with --low-impact recompute 30 fps")
        let restartAutoOff = Config.parse(["--width", "1194", "--height", "834", "--scale", "2",
                                           "--fps", "60", "--no-low-impact", "--no-auto-low-impact"],
                                          conditions: lowPower)
        expect(restartAutoOff.fps == 60 && !restartAutoOff.lowImpact && !restartAutoOff.autoLowImpact,
               "restart args with --no-auto-low-impact keep 60 in Low Power Mode")
        expect(Config.parse(["--bitrate", "100"]).bitrate == 1_000_000, "bitrate minimum clamp")
        expect(Config.parse(["--bitrate", "999999999"]).bitrate == 80_000_000, "bitrate maximum clamp")

        // Misc flags and errors.
        let misc = Config.parse(["--name", "Desk", "--no-arrange", "--no-cursor", "--verbose"])
        expect(misc.displayName == "Desk" && !misc.arrangeRightOfMain && !misc.showsCursor && misc.verbose, "misc flags")
        expect(Config.parse(["--help"]).showHelp, "--help shows help")
        expect(Config.parse(["--bogus"]).showHelp, "unknown option shows help")
        expect(Config.parse(["--width", "abc"]).pointWidth == 1194, "non-numeric width keeps default")

        // MARK: Passive auto-fit one-shot budget (restart propagation + coordinator)

        expect(!defaults.passiveAutoFitUsed, "default launch has passive auto-fit available")
        let passiveUsed = Config.parse(["--width", "1308", "--height", "792", "--scale", "2",
                                        "--fps", "60", "--bitrate", "16000000",
                                        "--http-port", "8787", "--ws-port", "8788",
                                        "--name", "SecondScreen", "--access-code", "123456",
                                        "--no-arrange", "--no-cursor", "--auto-size",
                                        "--low-impact", "--no-auto-low-impact",
                                        "--codec", "h264", "--passive-auto-fit-used"])
        expect(passiveUsed.passiveAutoFitUsed && passiveUsed.autoSize &&
               passiveUsed.pointWidth == 1308 && passiveUsed.pointHeight == 792 &&
               passiveUsed.lowImpact && passiveUsed.httpPort == 8787 && passiveUsed.wsPort == 8788,
               "restart args preserve --passive-auto-fit-used and other options")
        expect(!restartAuto.passiveAutoFitUsed && !restartFixed.passiveAutoFitUsed,
               "restart args without the flag keep passive auto-fit available")

        let passiveStart = Config.parse(["--width", "1194", "--height", "834", "--scale", "2", "--auto-size"])
        let coordFresh = GeometryCoordinator(current: passiveStart.geometry, fps: 60, autoSize: true,
                                             streamScale: 1.0, passiveAutoFitUsed: false)
        expect(!coordFresh.hasUsedPassiveAutoFit, "coordinator starts with passive budget unused")
        expect(!coordFresh.check(width: 1194, height: 834, dpr: 2, passive: true),
               "matching passive panel needs no restart")
        expect(!coordFresh.hasUsedPassiveAutoFit, "matching passive panel does not consume the budget")
        expect(coordFresh.check(width: 1389, height: 842, dpr: 2, passive: true),
               "first mismatched passive panel triggers auto-fit")
        expect(coordFresh.hasUsedPassiveAutoFit, "passive budget marked used before re-exec")

        let fittedPanel = Config.fromClient(screenWidth: 1389, screenHeight: 842, dpr: 2, fps: 60)!
        expectGeometry(fittedPanel, 1308, 792, 2, "1389x842@2 passive panel fits to 1308x792@2")
        let coordAfter = GeometryCoordinator(current: fittedPanel, fps: 60, autoSize: true,
                                             streamScale: 1.0, passiveAutoFitUsed: true)
        expect(!coordAfter.check(width: 1389, height: 842, dpr: 2, passive: true),
               "reconnected first passive page matches the fitted geometry")
        expect(!coordAfter.check(width: 1920, height: 1080, dpr: 1, passive: true),
               "second differing passive panel cannot restart again")
        expect(coordAfter.hasUsedPassiveAutoFit, "passive budget stays used after ignored request")
        expect(coordAfter.check(width: 1920, height: 1080, dpr: 1, passive: false),
               "active request still refits after passive budget was consumed")
        expect(coordAfter.hasUsedPassiveAutoFit, "active refit preserves the used passive budget")

        let coordActiveFresh = GeometryCoordinator(current: passiveStart.geometry, fps: 60, autoSize: true,
                                                   streamScale: 1.0, passiveAutoFitUsed: false)
        expect(coordActiveFresh.check(width: 1389, height: 842, dpr: 2, passive: false),
               "active auto-fit works on a fresh launch")
        expect(!coordActiveFresh.hasUsedPassiveAutoFit,
               "active auto-fit does not spend the passive budget")
        let coordFixed = GeometryCoordinator(current: passiveStart.geometry, fps: 60, autoSize: false,
                                             streamScale: 1.0, passiveAutoFitUsed: false)
        expect(!coordFixed.check(width: 1389, height: 842, dpr: 2, passive: true) &&
               !coordFixed.hasUsedPassiveAutoFit,
               "--no-auto-size never triggers passive auto-fit")

        // MARK: Stream resolution scale (decoupled from virtual-display backing)

        expect(Config.streamDimension(2448, streamScale: 0.5) == 1224 &&
               Config.streamDimension(1668, streamScale: 0.5) == 834 &&
               Config.streamDimension(2388, streamScale: 0.75) == 1792 &&
               Config.streamDimension(1668, streamScale: 0.75) == 1252 &&
               Config.streamDimension(2448, streamScale: 1.0) == 2448 &&
               Config.streamDimension(2448, streamScale: 0.25) == 612,
               "stream dimensions scale and round to even")
        expect(Config.streamDimension(2448, streamScale: 0.1) == 612 &&
               Config.streamDimension(2448, streamScale: 2.0) == 2448 &&
               Config.streamDimension(2448, streamScale: .nan) == 2448,
               "stream dimension clamps scale to 0.25...1.0")

        let streamDefault = Config.parse([])
        expect(streamDefault.streamScale == 1.0 &&
               streamDefault.streamPixelWidth == streamDefault.pixelWidth &&
               streamDefault.streamPixelHeight == streamDefault.pixelHeight &&
               streamDefault.streamBitrate == streamDefault.bitrate,
               "default stream is full backing pixels and full bitrate")
        let streamHalf = Config.parse(["--stream-scale", "0.5"])
        expect(streamHalf.streamScale == 0.5 && streamHalf.pixelWidth == 2388 && streamHalf.pixelHeight == 1668 &&
               streamHalf.streamPixelWidth == 1194 && streamHalf.streamPixelHeight == 834 &&
               streamHalf.streamBitrate == 4_000_000 && streamHalf.bitrate == 16_000_000,
               "0.5 stream scale halves 2x backing to 1x pixels and quarter-area bitrate")
        let streamThreeQuarter = Config.parse(["--stream-scale", "0.75"])
        expect(streamThreeQuarter.streamPixelWidth == 1792 && streamThreeQuarter.streamPixelHeight == 1252 &&
               streamThreeQuarter.streamBitrate == 9_000_000,
               "0.75 stream scale gives 1.5x pixels and 9 Mb/s target")
        expect(Config.parse(["--stream-scale", "0.1"]).streamScale == 0.25 &&
               Config.parse(["--stream-scale", "2"]).streamScale == 1.0 &&
               Config.parse(["--stream-scale", "nan"]).streamScale == 1.0 &&
               Config.parse(["--stream-scale"]).streamScale == 1.0,
               "invalid or missing --stream-scale falls back/clamps")
        expect(Config.parse(["--bitrate", "1000000", "--stream-scale", "0.25"]).streamBitrate == 1_000_000,
               "stream bitrate never drops below 1 Mb/s")

        // Sanitizer budget follows stream pixels while the backing display side cap
        // remains 4096. 1366x1024@2 and 1920x1080@2 fit natively at 60 fps with 0.5x
        // streams even though full 2x streams would overflow level-5.1 MB/frame.
        let half1366 = Config.sanitize(pointWidth: 1366, pointHeight: 1024, scale: 2, fps: 60, streamScale: 0.5)
        expectGeometry(half1366, 1366, 1024, 2, "1366x1024@2 native at 60 fps with 0.5 stream")
        let half1920 = Config.sanitize(pointWidth: 1920, pointHeight: 1080, scale: 2, fps: 60, streamScale: 0.5)
        expectGeometry(half1920, 1920, 1080, 2, "1920x1080@2 native at 60 fps with 0.5 stream")
        let full1920 = Config.sanitize(pointWidth: 1920, pointHeight: 1080, scale: 2, fps: 60)
        expect(full1920.pointWidth < 1920, "full 2x 1920x1080 stream downscales at 60 fps", full1920.description)
        let fitHalf = Config.fromClient(screenWidth: 1366, screenHeight: 1024, dpr: 2, fps: 60, streamScale: 0.5)
        expect(fitHalf?.pointWidth == 1366 && fitHalf?.pointHeight == 1024 && fitHalf?.scale == 2,
               "fromClient with 0.5 stream keeps 1366x1024@2 at 60 fps")
        let fitFull = Config.fromClient(screenWidth: 1366, screenHeight: 1024, dpr: 2, fps: 60)
        expectGeometry(fitFull!, 1176, 882, 2, "fromClient default stream still downscales 1366x1024@2")
        let explicitHalf = Config.parse(["--stream-scale", "0.5", "--width", "1366", "--height", "1024", "--scale", "2"])
        expectGeometry(explicitHalf.geometry, 1366, 1024, 2, "explicit 1366x1024@2 with 0.5 stream native")
        expect(explicitHalf.streamPixelWidth == 1366 && explicitHalf.streamPixelHeight == 1024 &&
               explicitHalf.streamBitrate == 4_000_000,
               "explicit 1366x1024@2 with 0.5 stream encodes 1366x1024 at 4 Mb/s")
        let lowImpactHalf = Config.parse(["--stream-scale", "0.5", "--low-impact", "--width", "1366", "--height", "1024", "--scale", "2"])
        expect(lowImpactHalf.fps == 30 && lowImpactHalf.geometry.pointWidth == 1366 &&
               lowImpactHalf.streamPixelWidth == 1366 && lowImpactHalf.streamBitrate == 4_000_000,
               "low-impact and 0.5 stream compose")
        let restartHalf = Config.parse(["--width", "1366", "--height", "1024", "--scale", "2",
                                        "--fps", "60", "--stream-scale", "0.5", "--no-low-impact",
                                        "--auto-low-impact"], conditions: nominal)
        expect(restartHalf.streamScale == 0.5 && restartHalf.streamPixelWidth == 1366 &&
               restartHalf.streamBitrate == 4_000_000 && restartHalf.geometry.pointWidth == 1366,
               "restart args preserve stream scale and native geometry")

        // Invariant sweep at 0.5 stream: stream macroblocks fit the level-5.1 budget,
        // display backing sides stay <=4096 and logical dimensions remain even.
        let streamSweep: [(Int, Int, Int, Int, Double)] = [
            (1194, 834, 2, 60, 0.5), (1366, 1024, 2, 60, 0.5), (1389, 970, 2, 60, 0.5),
            (1920, 1080, 2, 60, 0.5), (2560, 1440, 2, 60, 0.5), (1920, 1080, 2, 60, 0.75),
            (320, 240, 1, 60, 0.5), (970, 1389, 2, 30, 0.5),
        ]
        for (w, h, scale, fps, streamScale) in streamSweep {
            let got = Config.sanitize(pointWidth: w, pointHeight: h, scale: scale, fps: fps, streamScale: streamScale)
            let sw = Config.streamDimension(got.pixelWidth, streamScale: streamScale)
            let sh = Config.streamDimension(got.pixelHeight, streamScale: streamScale)
            let mbW = (sw + 15) / 16, mbH = (sh + 15) / 16
            let maxMBs = min(36864, Int(floor(983_040.0 / Double(fps))))
            expect(got.pixelWidth <= 4096 && got.pixelHeight <= 4096 &&
                   mbW * mbH <= maxMBs && got.pointWidth % 2 == 0 && got.pointHeight % 2 == 0 &&
                   sw >= 2 && sh >= 2 && sw % 2 == 0 && sh % 2 == 0,
                   "stream sweep \(w)x\(h)@\(scale) @\(fps) scale \(streamScale) -> \(got.description), stream \(sw)x\(sh)")
        }

        // MARK: Codec policy + RFC 6381 codec strings

        let codecDefault = Config.parse([])
        expect(codecDefault.codecMode == .h264 && codecDefault.effectiveVideoCodec == .h264,
               "H.264 is the compatible default codec")
        let codecAuto = Config.parse(["--codec", "auto"])
        expect(codecAuto.codecMode == .auto && codecAuto.effectiveVideoCodec == .hevc,
               "--codec auto starts HEVC with fallback allowed")
        let codecHevc = Config.parse(["--codec", "hevc"])
        expect(codecHevc.codecMode == .hevc && codecHevc.effectiveVideoCodec == .hevc,
               "--codec hevc forces HEVC")
        let codecUpper = Config.parse(["--codec", "H264"])
        expect(codecUpper.codecMode == .h264 && codecUpper.effectiveVideoCodec == .h264,
               "--codec accepts uppercase values")
        let codecBad = Config.parse(["--codec", "av1"])
        expect(codecBad.showHelp, "unknown --codec shows help")
        let codecRestart = Config.parse(["--codec", "auto", "--no-low-impact", "--auto-low-impact",
                                         "--stream-scale", "0.5", "--fps", "60"], conditions: nominal)
        expect(codecRestart.codecMode == .auto && codecRestart.effectiveVideoCodec == .hevc,
               "restart-style args preserve --codec auto")

        expect(VideoEncoder.hevcCodecString(hvcC: Data([0x01, 0x01, 0x60, 0x00, 0x00, 0x00,
                                                       0xB0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x78])) ==
               "hvc1.1.6.L120.B0",
               "HEVC hvcC → RFC 6381 Main L120 codec string")
        expect(VideoEncoder.hevcCodecString(hvcC: Data([0x01, 0x02, 0x60, 0x00, 0x00, 0x00,
                                                       0x90, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5D])) ==
               "hvc1.2.6.L93.90",
               "HEVC hvcC tier/profile/constraints codec string")
        expect(VideoEncoder.codecString(decoderConfig: Data([0x01, 0x64, 0x00, 0x33, 0xFF]),
                                        codec: .h264) == "avc1.640033",
               "H.264 avcC → RFC 6381 codec string")

        // MARK: FMP4 muxer setFPS keeps decode timeline continuity

        let muxer = FMP4Muxer(width: 64, height: 64, fps: 60, codec: .h264)
        _ = muxer.initSegment(config: Data([0x01, 0x64, 0x00, 0x1F, 0xFF]))
        _ = muxer.mediaSegment(sample: Data([0, 0, 0, 1, 0x65]), isKey: true)
        let m1 = muxer.timelineState
        expect(m1.sequence == 1 && m1.decodeTime == 1500 && m1.sampleDuration == 1500,
               "muxer starts at 60 fps (1500-tick samples)", "\(m1)")
        muxer.setFPS(30)
        let m2 = muxer.timelineState
        expect(m2.sequence == 1 && m2.decodeTime == 1500 && m2.sampleDuration == 3000,
               "muxer setFPS updates duration without resetting sequence/decodeTime", "\(m2)")
        _ = muxer.mediaSegment(sample: Data([0, 0, 0, 1, 0x41]), isKey: false)
        let m3 = muxer.timelineState
        expect(m3.sequence == 2 && m3.decodeTime == 4500 && m3.sampleDuration == 3000,
               "muxer continues timeline with new frame duration", "\(m3)")
        _ = muxer.initSegment(config: Data([0x01, 0x64, 0x00, 0x1F, 0xFF]))
        let m4 = muxer.timelineState
        expect(m4.sequence == 0 && m4.decodeTime == 0 && m4.sampleDuration == 3000,
               "muxer initSegment still resets sequence/decodeTime at cached anchor", "\(m4)")

        // MARK: AccessCodeStore persistence (file-backed, no app launch)

        expect(AccessCodeStore.isValid("123456") && AccessCodeStore.isValid("maple") &&
               !AccessCodeStore.isValid("abc") && !AccessCodeStore.isValid("12 34") &&
               !AccessCodeStore.isValid("") && !AccessCodeStore.isValid(String(repeating: "a", count: 65)),
               "AccessCodeStore validity rules")

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("secondscreen-code-tests-\(UUID().uuidString)", isDirectory: true)
        let codeURL = tmpRoot.appendingPathComponent("nested/access-code.txt")
        let firstStore = AccessCodeStore.loadOrCreate(fallback: "123456", url: codeURL)
        expect(firstStore.code == "123456" && firstStore.saved && firstStore.error == nil,
               "saved code created on first run", "\(firstStore)")
        let perms = ((try? FileManager.default.attributesOfItem(atPath: codeURL.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        expect(perms & 0o777 == 0o600, "access-code file is 0600", String(perms, radix: 8))
        let secondStore = AccessCodeStore.loadOrCreate(fallback: "999999", url: codeURL)
        expect(secondStore.code == "123456" && !secondStore.saved && secondStore.error == nil,
               "existing saved code reused across launches", "\(secondStore)")
        try? "  maple \n".write(to: codeURL, atomically: true, encoding: .utf8)
        let trimmedStore = AccessCodeStore.loadOrCreate(fallback: "999999", url: codeURL)
        expect(trimmedStore.code == "maple" && !trimmedStore.saved && trimmedStore.error == nil,
               "saved code whitespace trimmed", "\(trimmedStore)")
        try? "abc\n".write(to: codeURL, atomically: true, encoding: .utf8)
        let replacedStore = AccessCodeStore.loadOrCreate(fallback: "654321", url: codeURL)
        expect(replacedStore.code == "654321" && replacedStore.saved && replacedStore.error == nil,
               "invalid saved code replaced with fallback", "\(replacedStore)")
        let dirURL = tmpRoot.appendingPathComponent("dir-as-file", isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let failedStore = AccessCodeStore.loadOrCreate(fallback: "777777", url: dirURL)
        expect(failedStore.code == "777777" && !failedStore.saved && failedStore.error != nil,
               "unwritable store falls back without failing", "\(failedStore)")
        try? FileManager.default.removeItem(at: tmpRoot)

        print("config tests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
