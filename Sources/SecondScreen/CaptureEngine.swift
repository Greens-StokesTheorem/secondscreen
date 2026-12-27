import Foundation
import CoreMedia
import CoreVideo
import ScreenCaptureKit

enum CaptureError: LocalizedError {
    case displayNotFound(CGDirectDisplayID)
    case startFailed(String)

    var errorDescription: String? {
        switch self {
        case .displayNotFound(let id):
            return "ScreenCaptureKit cannot see display \(id)."
        case .startFailed(let reason):
            return "ScreenCaptureKit failed to start: \(reason)"
        }
    }
}

/// Minimal async FIFO mutex used to serialize ScreenCaptureKit stream control
/// (start/stop/configuration updates) without blocking any thread across awaits.
private final class CaptureControlLock {
    private let lock = NSLock()
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if tryAcquire() { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            park(continuation)
        }
    }

    private func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !locked {
            locked = true
            return true
        }
        return false
    }

    private func park(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if !locked {
            // Released between tryAcquire() and park(); take ownership and resume.
            locked = true
            lock.unlock()
            continuation.resume()
        } else {
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        if waiters.isEmpty {
            locked = false
            lock.unlock()
        } else {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        }
    }
}

/// Captures exactly one display (the virtual one) via ScreenCaptureKit.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onStop: ((Error?) -> Void)?

    private var stream: SCStream?
    private var streamConfiguration: SCStreamConfiguration?
    private var currentFps: Int
    private var currentDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
    private let control = CaptureControlLock()
    // Keep capture below AppKit/WindowServer priority so video work yields to the
    // pointer and UI on the main display when the system is busy.
    private let queue = DispatchQueue(label: "com.autumn.secondscreen.capture", qos: .userInitiated)
    private let config: Config
    private let stateLock = NSLock()
    private var _isRunning = false

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    private func setRunning(_ value: Bool) {
        stateLock.lock()
        _isRunning = value
        stateLock.unlock()
    }

    init(config: Config) {
        self.config = config
        self.currentFps = config.fps
    }

    static func shareableContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    }

    func start(displayID: CGDirectDisplayID) async throws {
        await control.acquire()
        do {
            try await startLocked(displayID: displayID)
            control.release()
        } catch {
            control.release()
            throw error
        }
    }

    private func startLocked(displayID: CGDirectDisplayID) async throws {
        await stopLocked()

        var target: SCDisplay?
        var lastError: Error?
        var sawMismatch: String?
        for attempt in 0..<25 {
            do {
                let content = try await Self.shareableContent()
                lastError = nil
                if attempt == 0 || attempt == 24 {
                    let list = content.displays.map {
                        "id=\($0.displayID) \($0.width)x\($0.height)@(\(Int($0.frame.origin.x)),\(Int($0.frame.origin.y)))"
                    }.joined(separator: ", ")
                    Log.shared.info("ScreenCaptureKit displays: [\(list)] (want id=\(displayID) " +
                                    "\(config.pointWidth)x\(config.pointHeight))")
                }
                if let candidate = content.displays.first(where: { $0.displayID == displayID }) {
                    // Guard against ever capturing the built-in screen by accident: the
                    // virtual display's size must match what we asked for. Accept a 1x
                    // fallback when WindowServer rejects the HiDPI mode but still gives
                    // us the exact requested backing-pixel dimensions (same pixel stream).
                    let logicalMatch = candidate.width == config.pointWidth && candidate.height == config.pointHeight
                    let pixelFallbackMatch = config.scale > 1 &&
                        candidate.width == config.pixelWidth && candidate.height == config.pixelHeight
                    if logicalMatch || pixelFallbackMatch {
                        if !logicalMatch {
                            Log.shared.warn("virtual display is at 1x \(candidate.width)x\(candidate.height); capturing fallback pixel stream")
                        }
                        target = candidate
                        break
                    }
                    sawMismatch = "display \(displayID) reports \(candidate.width)x\(candidate.height) " +
                                  "instead of \(config.pointWidth)x\(config.pointHeight) " +
                                  "(or fallback \(config.pixelWidth)x\(config.pixelHeight))"
                }
            } catch {
                lastError = error
                throw error
            }
            if attempt == 0 {
                Log.shared.info("waiting for the virtual display to appear in ScreenCaptureKit…")
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let display = target else {
            if let lastError { throw lastError }
            if let sawMismatch { throw CaptureError.startFailed(sawMismatch) }
            throw CaptureError.displayNotFound(displayID)
        }

        let fps = currentFps
        let streamConfig = makeStreamConfiguration(fps: fps)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        self.streamConfiguration = streamConfig
        currentDisplayID = displayID
        setRunning(true)
        Log.shared.info("capture started for display \(displayID) at " +
                        "\(config.streamPixelWidth)x\(config.streamPixelHeight) @\(fps)Hz" +
                        (config.streamScale < 1 ? " (stream \(String(format: "%.2g", config.streamScale))× of \(config.pixelWidth)x\(config.pixelHeight))" : ""))
    }

    private func makeStreamConfiguration(fps: Int) -> SCStreamConfiguration {
        let streamConfig = SCStreamConfiguration()
        streamConfig.width = config.streamPixelWidth
        streamConfig.height = config.streamPixelHeight
        streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        // Shallow queue: we always want the newest frame, never a backlog of old ones.
        streamConfig.queueDepth = 3
        streamConfig.showsCursor = config.showsCursor
        streamConfig.capturesAudio = false
        streamConfig.scalesToFit = true
        // Fill the stream frame when stream resolution is scaled (rounding even pixel
        // dimensions can differ from the display ratio by <0.1%); don't pillarbox.
        streamConfig.preservesAspectRatio = false
        // A display is fully opaque; let the capture pipeline skip alpha work.
        streamConfig.shouldBeOpaque = true
        return streamConfig
    }

    func stop() async {
        await control.acquire()
        await stopLocked()
        control.release()
    }

    private func stopLocked() async {
        guard let stream else { return }
        self.stream = nil
        self.streamConfiguration = nil
        setRunning(false)
        try? await stream.stopCapture()
    }

    /// Updates the active stream's frame interval without restarting capture, so
    /// frames keep flowing and the display/session stay connected. Serialized with
    /// start/stop; a no-op when the stream is absent or already at `fps` (the desired
    /// rate is still remembered for the next start).
    func updateFrameRate(_ fps: Int) async throws {
        let target = max(1, fps)
        await control.acquire()
        defer { control.release() }

        guard target != currentFps else { return }
        guard let stream else {
            currentFps = target
            Log.shared.info("capture frame rate set to \(target)Hz (no active stream; applies on next start)")
            return
        }
        let newConfig = makeStreamConfiguration(fps: target)
        do {
            try await stream.updateConfiguration(newConfig)
        } catch {
            Log.shared.warn("capture frame rate update to \(target)Hz failed: \(error.localizedDescription)")
            throw error
        }
        streamConfiguration = newConfig
        currentFps = target
        Log.shared.info("capture frame rate updated: display \(currentDisplayID) at " +
                        "\(config.streamPixelWidth)x\(config.streamPixelHeight) @\(target)Hz")
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        onFrame?(pixelBuffer)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.shared.error("capture stopped: \(error.localizedDescription)")
        setRunning(false)
        Task { [weak self] in
            guard let self else { return }
            await self.control.acquire()
            if self.stream === stream {
                self.stream = nil
                self.streamConfiguration = nil
            }
            self.control.release()
        }
        onStop?(error)
    }
}
