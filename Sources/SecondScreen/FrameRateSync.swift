import Foundation

/// Serializes and coalesces background capture-stream + virtual-display updates for
/// in-process frame-rate changes. For each target it updates ScreenCaptureKit first
/// (so the stream accepts the new cadence before WindowServer is asked to change the
/// display mode), then requests the in-place virtual-display refresh. Only the latest
/// requested rate is applied; the main thread never blocks on either operation.
final class FrameRateSync {
    private enum NextStep {
        case stop
        case idle
        case target(Int)
    }

    private let lock = NSLock()
    private let capture: CaptureEngine
    private let display: VirtualDisplay
    private var desiredFPS: Int?
    private var running = false
    private var stopped = false

    init(capture: CaptureEngine, display: VirtualDisplay) {
        self.capture = capture
        self.display = display
    }

    /// Queues a target rate. Returns immediately; a newer request supersedes any
    /// target that has not started yet so rapid toggles converge to the latest fps.
    func request(_ fps: Int) {
        let target = max(1, fps)
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        desiredFPS = target
        let shouldStart = !running
        if shouldStart { running = true }
        lock.unlock()
        if shouldStart {
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.run()
            }
        }
    }

    /// Prevents any further background capture/display updates (restart/shutdown).
    func stop() {
        lock.lock()
        stopped = true
        desiredFPS = nil
        lock.unlock()
    }

    private func nextStep() -> NextStep {
        lock.lock()
        defer { lock.unlock() }
        if stopped {
            running = false
            return .stop
        }
        guard let target = desiredFPS else {
            running = false
            return .idle
        }
        desiredFPS = nil
        return .target(target)
    }

    private func isSupersededOrStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped || desiredFPS != nil
    }

    private func stopSnapshot() -> (stopped: Bool, superseded: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (stopped, desiredFPS != nil)
    }

    private func run() async {
        while true {
            let target: Int
            switch nextStep() {
            case .stop, .idle:
                return
            case .target(let value):
                target = value
            }

            var applied = false
            var attempt = 0
            while !applied && attempt < 2 {
                attempt += 1
                do {
                    try await capture.updateFrameRate(target)
                    applied = true
                } catch {
                    Log.shared.warn("capture frame rate update to \(target) fps failed" +
                                    (attempt < 2 ? " — retrying" : "") + ": \(error.localizedDescription)")
                    if attempt < 2 {
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        if isSupersededOrStopped() { break }
                    }
                }
            }

            let snapshot = stopSnapshot()
            if snapshot.stopped { continue }
            // A newer toggle arrived while capture was updating: skip the stale display
            // apply and loop directly to the newest target (capture then display again).
            if snapshot.superseded { continue }
            display.requestRefreshRate(target)
        }
    }
}
