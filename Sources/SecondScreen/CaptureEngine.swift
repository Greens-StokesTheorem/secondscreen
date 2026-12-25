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

/// Captures exactly one display (the virtual one) via ScreenCaptureKit.
final class CaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((CVPixelBuffer) -> Void)?
    var onStop: ((Error?) -> Void)?

    private var stream: SCStream?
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
    }

    static func shareableContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    }

    func start(displayID: CGDirectDisplayID) async throws {
        await stop()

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
                    // virtual display's logical size must match what we asked for.
                    if candidate.width == config.pointWidth && candidate.height == config.pointHeight {
                        target = candidate
                        break
                    }
                    sawMismatch = "display \(displayID) reports \(candidate.width)x\(candidate.height) " +
                                  "instead of \(config.pointWidth)x\(config.pointHeight)"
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

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = config.streamPixelWidth
        streamConfig.height = config.streamPixelHeight
        streamConfig.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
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

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        setRunning(true)
        Log.shared.info("capture started for display \(displayID) at " +
                        "\(config.streamPixelWidth)x\(config.streamPixelHeight) @\(config.fps)Hz" +
                        (config.streamScale < 1 ? " (stream \(String(format: "%.2g", config.streamScale))× of \(config.pixelWidth)x\(config.pixelHeight))" : ""))
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        setRunning(false)
        try? await stream.stopCapture()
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
        self.stream = nil
        setRunning(false)
        onStop?(error)
    }
}
