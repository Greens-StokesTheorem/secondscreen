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

        // WindowServer-safe minimum: short side >= 480 pt, long side >= 800 pt.
        expectSanitize(640, 480, 1, 60, 800, 600, 1)
        expectSanitize(320, 240, 1, 60, 800, 600, 1)
        expectSanitize(320, 240, 2, 60, 800, 600, 2)     // 1600x1200 backing
        expectSanitize(720, 480, 1, 60, 800, 532, 1)
        expectSanitize(100, 50, 1, 60, 960, 480, 1)
        expectSanitize(640, 800, 1, 60, 640, 800, 1)     // already long side 800
        expectSanitize(640, 960, 2, 60, 640, 960, 2)

        // Phone-sized panels scale uniformly to satisfy both minimums.
        expectSanitize(390, 844, 2, 60, 480, 1038, 2)
        expectSanitize(844, 390, 2, 60, 1038, 480, 2)

        // Real iPad report seen in the field: raw screen.width/height 970x1389 @2
        // while the viewport/orientation was landscape 1389x842. Both orientations
        // sanitize consistently at 60 fps (same 1224x856 / 856x1224 backing budget).
        expectSanitize(1389, 970, 2, 60, 1224, 856, 2, "landscape-oriented 970x1389 panel @60")
        expectSanitize(970, 1389, 2, 60, 856, 1224, 2, "portrait-oriented 970x1389 panel @60")
        expectSanitize(1389, 970, 2, 30, 1388, 970, 2, "landscape-oriented 970x1389 panel @30")

        // Scale normalization: scale values >= 2 become 2x, anything else 1x.
        expectSanitize(800, 600, 3, 60, 800, 600, 2)
        expectSanitize(800, 600, 0, 60, 800, 600, 1)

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
            (320, 240, 1.0, 800, 600, 1),
            (320, 240, 2.0, 800, 600, 2),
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
        expect(defaults.fps == 60 && defaults.bitrate == 16_000_000, "default fps/bitrate")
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
        expectGeometry(tiny.geometry, 800, 600, 1, "explicit tiny geometry sanitized")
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
        expect(Config.parse(["--bitrate", "100"]).bitrate == 1_000_000, "bitrate minimum clamp")
        expect(Config.parse(["--bitrate", "999999999"]).bitrate == 80_000_000, "bitrate maximum clamp")

        // Misc flags and errors.
        let misc = Config.parse(["--name", "Desk", "--no-arrange", "--no-cursor", "--verbose"])
        expect(misc.displayName == "Desk" && !misc.arrangeRightOfMain && !misc.showsCursor && misc.verbose, "misc flags")
        expect(Config.parse(["--help"]).showHelp, "--help shows help")
        expect(Config.parse(["--bogus"]).showHelp, "unknown option shows help")
        expect(Config.parse(["--width", "abc"]).pointWidth == 1194, "non-numeric width keeps default")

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
