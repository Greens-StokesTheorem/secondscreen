import Foundation
import CoreGraphics
import VirtualDisplayBridge

enum VirtualDisplayError: LocalizedError {
    case privateAPIUnavailable
    case creationFailed
    case settingsRejected
    case didNotAppear
    case wrongBackingScale(expected: Int, actual: Int)

    var errorDescription: String? {
        switch self {
        case .privateAPIUnavailable:
            return "CoreGraphics no longer exposes CGVirtualDisplay on this macOS build."
        case .creationFailed:
            return "CGVirtualDisplay could not be created."
        case .settingsRejected:
            return "CGVirtualDisplay rejected the requested mode."
        case .didNotAppear:
            return "The virtual display was created but never joined the display list."
        case .wrongBackingScale(let expected, let actual):
            return "Virtual display came up at \(actual)x backing instead of \(expected)x."
        }
    }
}

/// Owns the CGVirtualDisplay and makes sure macOS actually attaches it as a HiDPI
/// extended desktop to the right of the built-in screen.
final class VirtualDisplay {
    private var raw: SSVirtualDisplay?
    let config: Config
    private(set) var displayID: CGDirectDisplayID = kCGNullDirectDisplay

    init(config: Config) {
        self.config = config
    }

    func start() throws -> CGDirectDisplayID {
        guard SSVirtualDisplayClassesAvailable() else {
            throw VirtualDisplayError.privateAPIUnavailable
        }
        guard let display = SSVirtualDisplay(
            name: config.displayName,
            pointWidth: UInt32(config.pointWidth),
            pointHeight: UInt32(config.pointHeight),
            scale: UInt32(config.scale),
            refreshRate: Double(config.fps)
        ) else {
            throw VirtualDisplayError.creationFailed
        }

        guard display.apply() else {
            throw VirtualDisplayError.settingsRejected
        }
        raw = display
        displayID = display.displayID
        Log.shared.info("virtual display created: id=\(displayID) " +
                        "\(config.pointWidth)x\(config.pointHeight) pt -> " +
                        "\(config.pixelWidth)x\(config.pixelHeight) px @\(config.fps)Hz")

        display.onTermination = { [weak self] in
            Log.shared.warn("virtual display was detached by the system")
            self?.displayID = kCGNullDirectDisplay
        }

        guard waitUntilActive(displayID, timeout: 8.0) else {
            display.invalidate()
            raw = nil
            throw VirtualDisplayError.didNotAppear
        }

        ensureMode()

        if config.arrangeRightOfMain {
            arrangeRightOfMain()
        }

        return displayID
    }

    func stop() {
        raw?.onTermination = nil
        raw?.invalidate()
        raw = nil
        displayID = kCGNullDirectDisplay
    }

    /// Changes the virtual display's refresh rate in place (same geometry, scale,
    /// display ID, arrangement and mirroring). Verifies that the display mode now
    /// reports the requested rate; returns false on rejection or mismatch so the
    /// caller can fall back to a full restart.
    func setRefreshRate(_ fps: Int) -> Bool {
        guard let raw, displayID != kCGNullDirectDisplay else {
            Log.shared.warn("virtual display refresh update failed: display is not active")
            return false
        }
        let target = Double(max(1, fps))
        guard raw.updateRefreshRate(target) else {
            Log.shared.warn("virtual display rejected refresh rate \(fps)Hz (id=\(displayID))")
            return false
        }
        guard let mode = CGDisplayCopyDisplayMode(displayID) else {
            Log.shared.warn("virtual display refresh update: no mode for id=\(displayID) after apply")
            return false
        }
        let actual = mode.refreshRate
        let tolerance = max(0.5, target * 0.01)
        guard abs(actual - target) <= tolerance else {
            Log.shared.warn(String(format: "virtual display refresh mismatch: requested %dHz, mode reports %.2fHz (id=%u)",
                                   fps, actual, displayID))
            return false
        }
        Log.shared.info(String(format: "virtual display refresh updated: id=%u %dx%d pt -> %dx%d px @%dHz (mode %.2fHz)",
                               displayID, config.pointWidth, config.pointHeight,
                               config.pixelWidth, config.pixelHeight, fps, actual))
        return true
    }

    // MARK: - Registration / mode

    private func waitUntilActive(_ id: CGDirectDisplayID, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if Self.activeDisplayIDs().contains(id) { return true }
            Thread.sleep(forTimeInterval: 0.002)
        } while Date() < deadline
        return false
    }

    static func activeDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    private func currentBackingScale(_ id: CGDirectDisplayID) -> Int {
        guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else { return 0 }
        return mode.pixelWidth / mode.width
    }

    /// macOS remembers a resolution per display identity. Verify both the logical
    /// size and backing scale; select the exact matching mode through a display
    /// transaction if WindowServer chose anything else.
    private func ensureMode() {
        guard let mode = CGDisplayCopyDisplayMode(displayID) else {
            Log.shared.warn("virtual display has no mode after attach")
            return
        }
        let actual = mode.width > 0 ? mode.pixelWidth / mode.width : 0
        let matches = mode.width == config.pointWidth && mode.height == config.pointHeight && actual == config.scale
        Log.shared.info("virtual display mode: \(mode.width)x\(mode.height) pt / " +
                        "\(mode.pixelWidth)x\(mode.pixelHeight) px, backing \(actual)x")
        if !matches {
            Log.shared.warn("requested \(config.pointWidth)x\(config.pointHeight) pt backing \(config.scale)x; " +
                            "forcing matching mode")
            forceMode()
            if let after = CGDisplayCopyDisplayMode(displayID) {
                let afterScale = after.width > 0 ? after.pixelWidth / after.width : 0
                Log.shared.info("virtual display mode after force: \(after.width)x\(after.height) pt / " +
                                "\(after.pixelWidth)x\(after.pixelHeight) px, backing \(afterScale)x")
            }
        }
    }

    private func forceMode() {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue!] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode],
              let wanted = modes.first(where: {
                  $0.width == config.pointWidth
                      && $0.height == config.pointHeight
                      && $0.pixelWidth == config.pointWidth * config.scale
              }) else {
            Log.shared.warn("no matching HiDPI mode found to force")
            return
        }

        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else {
            Log.shared.warn("could not begin display configuration to set mode")
            return
        }
        CGConfigureDisplayWithDisplayMode(configuration, displayID, wanted, nil)
        let status = CGCompleteDisplayConfiguration(configuration, .permanently)
        Log.shared.info("forced virtual display mode: \(wanted.width)x\(wanted.height) pt / " +
                        "\(wanted.pixelWidth)x\(wanted.pixelHeight) px (status \(status.rawValue))")
    }

    /// Place the virtual display directly to the right of the built-in display, top-aligned,
    /// and make sure it is an extended desktop (not a mirror of the built-in panel).
    private func arrangeRightOfMain() {
        let mainID = CGMainDisplayID()
        let mainBounds = CGDisplayBounds(mainID)
        let current = CGDisplayBounds(displayID)
        let mirrorMaster = CGDisplayMirrorsDisplay(displayID)
        let isMirrored = mirrorMaster != kCGNullDirectDisplay
        let desiredX = Int32(mainBounds.maxX)
        let desiredY = Int32(mainBounds.minY)
        let alreadyPlaced = Int32(current.origin.x) == desiredX && Int32(current.origin.y) == desiredY

        if !isMirrored && alreadyPlaced {
            return
        }

        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else {
            Log.shared.warn("could not begin display configuration to arrange the display")
            return
        }
        if isMirrored {
            CGConfigureDisplayMirrorOfDisplay(configuration, displayID, kCGNullDirectDisplay)
        }
        CGConfigureDisplayOrigin(configuration, displayID, desiredX, desiredY)
        let status = CGCompleteDisplayConfiguration(configuration, .permanently)
        let placed = CGDisplayBounds(displayID)
        let newMirror = CGDisplayMirrorsDisplay(displayID)
        Log.shared.info("arranged virtual display at (\(Int(placed.origin.x)),\(Int(placed.origin.y))) " +
                        "\(Int(placed.width))x\(Int(placed.height)) right of main " +
                        "\(Int(mainBounds.width))x\(Int(mainBounds.height)), mirror=\(newMirror) " +
                        "(status \(status.rawValue), wasMirrored=\(isMirrored))")
    }
}
