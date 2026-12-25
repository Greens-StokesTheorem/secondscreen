// Synthetic encoder benchmark / mux validation comparing H.264 and HEVC with the
// real VideoEncoder + FMP4Muxer code. No virtual display or screen capture needed.
// Usage: swiftc ... VideoCodec.swift VideoEncoder.swift FMP4Muxer.swift Log.swift \
//          bench/codec-bench.swift -o /tmp/codec-bench && /tmp/codec-bench [--json out.json] [--out-dir dir]
import Foundation
import CoreMedia
import CoreVideo

struct Scenario {
    let name: String
    let width: Int
    let height: Int
    let fps: Int
    let seconds: Int
    let bitrate: Int
}

final class Recorder {
    let lock = NSLock()
    var config: Data?
    var outputs: [Int: (data: Data, isKey: Bool)] = [:]
    var dropped = 0
    var totalOutputs: Int { outputs.count }
}

func makeTemplate(width: Int, height: Int) -> [UInt8] {
    var y = [UInt8](repeating: 205, count: width * height)
    func fillRect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ value: UInt8) {
        let xa = max(0, min(width, x0)), xb = max(0, min(width, x1))
        let ya = max(0, min(height, y0)), yb = max(0, min(height, y1))
        guard xb > xa, yb > ya else { return }
        for row in ya..<yb {
            let start = row * width + xa
            y.replaceSubrange(start..<(start + xb - xa), with: repeatElement(value, count: xb - xa))
        }
    }
    fillRect(0, 0, width, max(2, height / 18), 38)                 // menu bar
    fillRect(0, height / 18, width / 5, height, 175)                // sidebar
    fillRect(width / 5, height / 18, width, height / 18 + 3, 120)
    var yPos = height / 18 + 30
    var line = 0
    while yPos + 14 < height {
        let indent = (line % 3) * 26 + width / 5 + 24
        let length = min(width - indent - 30, 180 + (line * 97) % 520)
        fillRect(indent, yPos, indent + length, yPos + 9, 70)
        fillRect(indent, yPos + 11, indent + length / 2, yPos + 14, 115)
        yPos += 34
        line += 1
    }
    return y
}

func encodeScenario(_ scenario: Scenario, codec: VideoCodec, outDir: String?) -> [String: Any] {
    let queue = DispatchQueue(label: "codec-bench.callback")
    let recorder = Recorder()
    var encoder: VideoEncoder?
    do {
        encoder = try VideoEncoder(width: scenario.width, height: scenario.height, fps: scenario.fps,
                                   bitrate: scenario.bitrate, codec: codec, callbackQueue: queue)
    } catch {
        return ["name": scenario.name, "codec": codec.rawValue, "error": String(describing: error)]
    }
    guard let enc = encoder else { fatalError("encoder") }
    enc.onConfig = { data in
        recorder.lock.lock(); recorder.config = data; recorder.lock.unlock()
    }
    enc.onOutput = { token, data, isKey in
        recorder.lock.lock(); recorder.outputs[token] = (data, isKey); recorder.lock.unlock()
    }
    enc.onDropped = { token, _ in
        recorder.lock.lock(); recorder.dropped += 1; recorder.lock.unlock()
    }

    let template = makeTemplate(width: scenario.width, height: scenario.height)
    let uvWidth = scenario.width / 2
    let uvHeight = scenario.height / 2
    let frames = scenario.fps * scenario.seconds
    let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferWidthKey as String: scenario.width,
        kCVPixelBufferHeightKey as String: scenario.height,
    ]
    let frameInterval = 1.0 / Double(scenario.fps)
    var fillSeconds = 0.0
    var retainedBuffers: [CVPixelBuffer] = []
    let wallStart = Date()
    for i in 0..<frames {
        var pbOut: CVPixelBuffer?
        CVPixelBufferCreate(nil, scenario.width, scenario.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            attrs as CFDictionary, &pbOut)
        guard let pb = pbOut else { fatalError("pixel buffer") }
        let fillStart = Date()
        CVPixelBufferLockBaseAddress(pb, [])
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            template.withUnsafeBufferPointer { src in
                for row in 0..<scenario.height {
                    memcpy(yBase + row * yStride, src.baseAddress! + row * scenario.width, scenario.width)
                }
            }
            // Moving window/box and a blinking block provide continuous screen-like motion.
            let boxW = min(170, scenario.width / 5)
            let boxH = min(110, scenario.height / 5)
            let bx = (i * 17) % max(1, scenario.width - boxW)
            let by = (i * 11) % max(1, scenario.height - boxH)
            for row in by..<(by + boxH) {
                memset(yBase + row * yStride + bx, i % 2 == 0 ? 242 : 92, boxW)
            }
            let sx = max(0, scenario.width / 5 + 20)
            for row in (scenario.height - 60)..<(scenario.height - 16) {
                let off = sx + ((i * 13) % max(1, scenario.width / 3))
                memset(yBase + row * yStride + off, 234, min(80, scenario.width - off))
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            for row in 0..<uvHeight {
                memset(uvBase + row * uvStride, 128, uvWidth)
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        fillSeconds += Date().timeIntervalSince(fillStart)

        enc.encode(pb, forceKey: i == 0, token: i)
        // Keep every submitted buffer alive until all outputs arrive so VideoToolbox
        // can never observe a recycled synthetic frame while encoding.
        retainedBuffers.append(pb)
        // Pace at the frame rate so VideoToolbox's real-time queue never backs up.
        let deadline = wallStart.addingTimeInterval(Double(i + 1) * frameInterval)
        let now = Date()
        if deadline > now { Thread.sleep(forTimeInterval: deadline.timeIntervalSince(now)) }
    }
    let waitDeadline = Date().addingTimeInterval(10)
    while Date() < waitDeadline {
        recorder.lock.lock()
        let count = recorder.outputs.count + recorder.dropped
        recorder.lock.unlock()
        if count >= frames { break }
        Thread.sleep(forTimeInterval: 0.01)
    }
    let wallMs = Date().timeIntervalSince(wallStart) * 1000

    recorder.lock.lock()
    let config = recorder.config
    let outputs = recorder.outputs
    let dropped = recorder.dropped
    recorder.lock.unlock()

    var mediaBytes = 0
    var keyFrames = 0
    var keyBytes = 0
    var initBytes = 0
    var muxData = Data()
    var muxed = false
    if let config {
        let muxer = FMP4Muxer(width: scenario.width, height: scenario.height,
                              fps: scenario.fps, codec: codec)
        let initSegment = muxer.initSegment(config: config)
        initBytes = initSegment.count
        muxData.append(initSegment)
        var missing = 0
        for token in 0..<frames {
            guard let out = outputs[token] else { missing += 1; continue }
            mediaBytes += out.data.count
            if out.isKey { keyFrames += 1; keyBytes += out.data.count }
            muxData.append(muxer.mediaSegment(sample: out.data, isKey: out.isKey))
        }
        muxed = missing == 0
        if let outDir {
            let path = "\(outDir)/secondscreen-codec-\(codec.rawValue)-\(scenario.name).mp4"
            try? muxData.write(to: URL(fileURLWithPath: path))
        }
    }
    enc.invalidate()
    withExtendedLifetime(retainedBuffers) {}
    let codecString = config.map { VideoEncoder.codecString(decoderConfig: $0, codec: codec) } ?? "nil"
    let duration = Double(frames) / Double(scenario.fps)
    return [
        "name": scenario.name,
        "codec": codec.rawValue,
        "width": scenario.width,
        "height": scenario.height,
        "fps": scenario.fps,
        "frames": frames,
        "seconds": duration,
        "targetBitrate": scenario.bitrate,
        "configBytes": config?.count ?? 0,
        "initSegmentBytes": initBytes,
        "codecString": codecString,
        "outputs": outputs.count,
        "dropped": dropped,
        "keyFrames": keyFrames,
        "keyFrameBytes": keyBytes,
        "mediaBytes": mediaBytes,
        "avgMbps": duration > 0 ? Double(mediaBytes) * 8 / duration / 1_000_000 : 0,
        "wallMs": wallMs,
        "fillMs": fillSeconds * 1000,
        "muxedAll": muxed,
        "muxBytes": muxData.count,
    ]
}

@main
struct CodecBench {
    static func main() {
        var jsonOut: String?
        var outDir: String?
        var args = Array(CommandLine.arguments.dropFirst())
        while !args.isEmpty {
            let a = args.removeFirst()
            if a == "--json", let v = args.first { jsonOut = v; args.removeFirst() }
            else if a == "--out-dir", let v = args.first { outDir = v; args.removeFirst() }
        }
        let scenarios = [
            Scenario(name: "1194x834-60", width: 1194, height: 834, fps: 60, seconds: 3, bitrate: 4_000_000),
            Scenario(name: "1194x834-30", width: 1194, height: 834, fps: 30, seconds: 3, bitrate: 4_000_000),
            Scenario(name: "2388x1668-60", width: 2388, height: 1668, fps: 60, seconds: 2, bitrate: 16_000_000),
        ]
        var results: [[String: Any]] = []
        for scenario in scenarios {
            for codec in [VideoCodec.h264, VideoCodec.hevc] {
                let r = encodeScenario(scenario, codec: codec, outDir: outDir)
                results.append(r)
                let mbps = (r["avgMbps"] as? Double) ?? -1
                print("\(scenario.name) \(codec.rawValue): bytes=\(r["mediaBytes"] ?? 0) avg=\(String(format: "%.2f", mbps)) Mb/s " +
                      "keyframes=\(r["keyFrames"] ?? 0) dropped=\(r["dropped"] ?? 0) codec=\(r["codecString"] ?? "") wall=\(Int((r["wallMs"] as? Double) ?? 0))ms")
            }
        }
        let data = try? JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        if let jsonOut, let data { try? data.write(to: URL(fileURLWithPath: jsonOut)) }
    }
}
