import Foundation

/// Decides whether a browser-reported panel geometry differs from the running virtual
/// display and triggers an asynchronous process re-exec so the whole display/capture/
/// encoder stack is rebuilt at the new size.
final class GeometryCoordinator {
    private let lock = NSLock()
    private let current: DisplayGeometry
    private var fps: Int
    private let autoSize: Bool
    private let streamScale: Double
    private var restarting = false
    /// At most one passive-triggered auto-fit per launch lineage (persisted across
    /// execv). Active requests always remain allowed.
    private var passiveAutoFitUsed: Bool

    /// Called on the main queue with the sanitized geometry to apply, the raw
    /// client-requested geometry (kept as the canonical size across fps changes), and
    /// the passive-auto-fit-used flag to carry into the restarted process.
    var onRestart: ((DisplayGeometry, DisplayGeometry, Bool) -> Void)?

    init(current: DisplayGeometry, fps: Int, autoSize: Bool, streamScale: Double = 1.0,
         passiveAutoFitUsed: Bool = false) {
        self.current = current
        self.fps = fps
        self.autoSize = autoSize
        self.streamScale = streamScale
        self.passiveAutoFitUsed = passiveAutoFitUsed
    }

    /// Thread-safe snapshot of the one-shot passive budget (used by tests).
    var hasUsedPassiveAutoFit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return passiveAutoFitUsed
    }

    /// Updates the effective fps used to sanitize future client geometry reports
    /// (e.g. after an in-process low-impact/adaptive rate change).
    func updateFPS(_ fps: Int) {
        lock.lock()
        self.fps = fps
        lock.unlock()
    }

    /// Returns true when the caller should hold the client (a restart is scheduled or
    /// already in progress). Returns false when geometry matches, auto-size is off, or
    /// a passive request arrives after this launch lineage already spent its one
    /// passive auto-fit (ignored so idle pages cannot ping-pong re-execs; activating
    /// the page later refits through the active path).
    func check(width: Int, height: Int, dpr: Double, passive: Bool = false) -> Bool {
        guard autoSize else { return false }
        guard let request = Config.clientRequest(screenWidth: width, screenHeight: height, dpr: dpr) else {
            return false
        }

        lock.lock()
        if restarting {
            lock.unlock()
            return true
        }
        guard let wanted = Config.fromClient(screenWidth: width, screenHeight: height, dpr: dpr,
                                             fps: fps, streamScale: streamScale) else {
            lock.unlock()
            return false
        }
        if wanted == current {
            lock.unlock()
            return false
        }
        if passive && passiveAutoFitUsed {
            lock.unlock()
            Log.shared.info("auto-fit: ignoring passive panel \(width)x\(height) css " +
                            "@\(String(format: "%.2f", dpr))x -> \(wanted.description) " +
                            "(current \(current.description)); passive auto-fit already used this launch")
            return false
        }
        if passive { passiveAutoFitUsed = true }
        restarting = true
        let used = passiveAutoFitUsed
        lock.unlock()

        Log.shared.info("auto-fit: client panel \(width)x\(height) css @\(String(format: "%.2f", dpr))x -> " +
                        "\(wanted.description) (current \(current.description)); reconfiguring")
        DispatchQueue.main.async { [weak self] in
            self?.onRestart?(wanted, request, used)
        }
        return true
    }
}
