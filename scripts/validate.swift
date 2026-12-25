// Validates a recorded SecondScreen fMP4 with AVFoundation: parses the container,
// decodes every video sample, and reports dimensions / duration / frame count.
// Usage: swift scripts/validate.swift /tmp/secondscreen-capture.mp4
import Foundation
import AVFoundation
import CoreVideo

let path = CommandLine.arguments.dropFirst().first ?? "/tmp/secondscreen-capture.mp4"
let url = URL(fileURLWithPath: path)
let asset = AVURLAsset(url: url)

let semaphore = DispatchSemaphore(value: 0)
var exitCode: Int32 = 0

Task {
    do {
        let isPlayable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        print("isPlayable=\(isPlayable) duration=\(String(format: "%.3f", duration.seconds))s tracks=\(tracks.count)")
        guard let track = tracks.first else { exitCode = 1; semaphore.signal(); return }
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)
        print("naturalSize=\(Int(size.width))x\(Int(size.height)) nominalFps=\(fps)")

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            print("cannot add reader output")
            exitCode = 1; semaphore.signal(); return
        }
        reader.add(output)
        guard reader.startReading() else {
            print("startReading failed: \(String(describing: reader.error))")
            exitCode = 1; semaphore.signal(); return
        }
        var frames = 0
        var firstPTS = Double.nan
        var lastPTS = 0.0
        var keyframes = 0
        while let sample = output.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if firstPTS.isNaN { firstPTS = pts }
            lastPTS = pts
            frames += 1
            if frames <= 3 {
                let dims: String
                if let pb = CMSampleBufferGetImageBuffer(sample) {
                    dims = "\(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))"
                } else { dims = "no-buffer" }
                print("frame \(frames): pts=\(String(format: "%.4f", pts)) \(dims)")
            }
        }
        let status = reader.status
        print("reader status=\(status.rawValue) (\(status == .completed ? "completed" : "error")) frames=\(frames) pts=\(String(format: "%.3f", firstPTS))..\(String(format: "%.3f", lastPTS))")
        if let error = reader.error { print("reader error: \(error)") }
        if status != .completed || frames == 0 { exitCode = 1 }
    } catch {
        print("error: \(error)")
        exitCode = 1
    }
    semaphore.signal()
}

semaphore.wait()
exit(exitCode)
