import Foundation

/// Decides whether a browser-reported panel geometry differs from the running virtual
/// display and triggers an asynchronous process re-exec so the whole display/capture/
/// encoder stack is rebuilt at the new size.
final class GeometryCoordinator {
    private let lock = NSLock()
    private let current: DisplayGeometry
    private let fps: Int
    private let autoSize: Bool
    private let streamScale: Double
    private var restarting = false

    /// Called on the main queue with the sanitized geometry to apply and the raw
    /// client-requested geometry (kept as the canonical size across fps changes).
    var onRestart: ((DisplayGeometry, DisplayGeometry) -> Void)?

    init(current: DisplayGeometry, fps: Int, autoSize: Bool, streamScale: Double = 1.0) {
        self.current = current
        self.fps = fps
        self.autoSize = autoSize
        self.streamScale = streamScale
    }

    /// Returns true when the caller should hold the client (a restart is scheduled or
    /// already in progress). Returns false when geometry matches or auto-size is off.
    func check(width: Int, height: Int, dpr: Double) -> Bool {
        guard autoSize else { return false }
        guard let request = Config.clientRequest(screenWidth: width, screenHeight: height, dpr: dpr),
              let wanted = Config.fromClient(screenWidth: width, screenHeight: height, dpr: dpr,
                                             fps: fps, streamScale: streamScale) else {
            return false
        }

        lock.lock()
        if restarting {
            lock.unlock()
            return true
        }
        if wanted == current {
            lock.unlock()
            return false
        }
        restarting = true
        lock.unlock()

        Log.shared.info("auto-fit: client panel \(width)x\(height) css @\(String(format: "%.2f", dpr))x -> " +
                        "\(wanted.description) (current \(current.description)); reconfiguring")
        DispatchQueue.main.async { [weak self] in
            self?.onRestart?(wanted, request)
        }
        return true
    }
}
