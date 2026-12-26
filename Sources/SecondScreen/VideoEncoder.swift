import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// Hardware H.264 encoder using VideoToolbox's standard real-time rate control
/// (no frame reordering, max frame delay 0). This mode was chosen over the
/// low-latency rate-control variant because it never drops forced keyframes,
/// which keeps the warm anchor + instant-join cache reliable under churn.
final class VideoEncoder {
    var onConfig: ((Data) -> Void)?
    /// (token, data, isKeyframe) for every emitted sample.
    var onOutput: ((Int, Data, Bool) -> Void)?
    /// (token, wasForcedKeyframe) when VideoToolbox drops/rejects an encode.
    var onDropped: ((Int, Bool) -> Void)?

    private let callbackQueue: DispatchQueue
    private let width: Int
    private let height: Int
    private(set) var fps: Int
    let codec: VideoCodec
    private var session: VTCompressionSession?
    private var lastConfig: Data?
    private var frameIndex: Int64 = 0
    private var lastErrorLog = Date.distantPast
    private let dropLock = NSLock()
    private var _droppedFrames = 0

    /// Frames VideoToolbox accepted but chose not to emit (status 0, nil sample).
    var droppedFrames: Int {
        dropLock.lock()
        defer { dropLock.unlock() }
        return _droppedFrames
    }

    init(width: Int, height: Int, fps: Int, bitrate: Int,
         codec: VideoCodec = .h264, callbackQueue: DispatchQueue) throws {
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.callbackQueue = callbackQueue

        var created: VTCompressionSession?
        let spec: [String: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
        ]
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )

        guard status == noErr, let session = created else {
            throw NSError(domain: "SecondScreen.VideoEncoder", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Could not create an H.264 compression session (status \(status)).",
            ])
        }

        self.session = session

        var rejected: [String] = []
        func set(_ key: CFString, _ value: CFTypeRef) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr { rejected.append("\(key)=\(status)") }
        }

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel,
            codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0))
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        if codec == .h264 {
            set(kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CABAC)
        }
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        // Keep a keyframe at least every 2 s of the encoded media timeline. They are
        // required for reliable MSE random access on iPad Safari: buffer eviction and
        // latency catch-up seeks need a recent sync frame, otherwise playback can
        // stall until the next forced keyframe/reconnect. In sparse idle streams PTS
        // advances per encoded frame, so this costs nearly nothing while static.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 2))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2))
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate))
        // Hard ceiling so a screen change cannot burst far past what the link can carry.
        let bytesPerSecond = Double(bitrate) * 1.5 / 8.0
        set(kVTCompressionPropertyKey_DataRateLimits,
            [NSNumber(value: bytesPerSecond), NSNumber(value: 1.0)] as CFArray)
        if codec == .h264 {
            // Cap H.264 QP for sharp screen text; HEVC's quantizer mapping differs
            // and the default rate control is used instead.
            set(kVTCompressionPropertyKey_MaxAllowedFrameQP, NSNumber(value: 26))
        }

        VTCompressionSessionPrepareToEncodeFrames(session)

        var hardware: CFTypeRef?
        withUnsafeMutablePointer(to: &hardware) { pointer in
            _ = VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                      allocator: kCFAllocatorDefault,
                                      valueOut: UnsafeMutableRawPointer(pointer))
        }
        let hardwareText: String
        if let number = hardware as? NSNumber {
            hardwareText = number.boolValue ? "hardware" : "software"
        } else {
            hardwareText = "unknown"
        }
        Log.shared.info("\(codec.displayName) encoder ready: \(width)x\(height) @\(fps)Hz, " +
                        "target \(bitrate / 1_000_000) Mb/s, \(hardwareText), real-time")
        if !rejected.isEmpty {
            Log.shared.info("encoder properties not applied: \(rejected.joined(separator: ", "))")
        }
    }

    deinit { invalidate() }

    func encode(_ pixelBuffer: CVPixelBuffer, forceKey: Bool, token: Int) {
        guard let session else {
            callbackQueue.async { [weak self] in self?.onDropped?(token, forceKey) }
            return
        }
        // A monotonic media clock independent of wall gaps. The MP4 timeline is
        // generated by FMP4Muxer from the same fps, and keeping encoder PTS contiguous
        // prevents sparse idle frames from being mistaken for elapsed time (which
        // would force oversized periodic keyframes or rate-control drops).
        let pts = CMTime(value: frameIndex, timescale: CMTimeScale(fps))
        frameIndex += 1
        let properties: CFDictionary? = forceKey
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self else { return }
            if status != noErr {
                let now = Date()
                if now.timeIntervalSince(self.lastErrorLog) > 2 {
                    self.lastErrorLog = now
                    Log.shared.error("VideoToolbox encode failed (status \(status))")
                }
                self.callbackQueue.async { self.onDropped?(token, forceKey) }
                return
            }
            // Status 0 with a nil sample buffer is VideoToolbox deliberately dropping a
            // frame (low-latency rate control does this under pressure); not an error.
            guard let sampleBuffer else {
                self.dropLock.lock()
                self._droppedFrames += 1
                self.dropLock.unlock()
                self.callbackQueue.async { self.onDropped?(token, forceKey) }
                return
            }
            self.callbackQueue.async { self.handle(sampleBuffer, token: token) }
        }
        if status != noErr {
            let now = Date()
            if now.timeIntervalSince(lastErrorLog) > 2 {
                lastErrorLog = now
                Log.shared.error("VTCompressionSessionEncodeFrame rejected (status \(status))")
            }
            callbackQueue.async { [weak self] in self?.onDropped?(token, forceKey) }
        }
    }

    /// Changes the encoder frame rate in place. Must run serialized with `encode`
    /// (StreamPipeline enqueues it on its encodeQueue), so frames in flight and later
    /// frames share a consistent PTS clock. Rescales `frameIndex` so the next frame's
    /// presentation time continues from the current media time without a jump.
    func updateFrameRate(_ newFPS: Int) {
        let target = max(1, newFPS)
        guard target != fps else { return }
        let oldFPS = fps
        let oldFrameIndex = frameIndex
        var rescaled = Int64((Double(oldFrameIndex) * Double(target) / Double(oldFPS)).rounded())
        if oldFrameIndex > 0 {
            // Keep the next PTS strictly after the last emitted frame's media time.
            let lastTime = Double(oldFrameIndex - 1) / Double(oldFPS)
            while Double(rescaled) / Double(target) <= lastTime { rescaled += 1 }
        }
        rescaled = max(0, rescaled)
        fps = target
        frameIndex = rescaled

        guard let session else {
            Log.shared.info("\(codec.displayName) encoder frame rate updated: \(width)x\(height) @\(target)Hz (session inactive)")
            return
        }
        var rejected: [String] = []
        func set(_ key: CFString, _ value: CFTypeRef) {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr { rejected.append("\(key)=\(status)") }
        }
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: target))
        // Same 2 s keyframe cadence as the initial session setup.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: target * 2))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2))
        Log.shared.info("\(codec.displayName) encoder frame rate updated: \(width)x\(height) @\(target)Hz (was \(oldFPS)Hz)")
        if !rejected.isEmpty {
            Log.shared.warn("encoder frame rate properties rejected: \(rejected.joined(separator: ", "))")
        }
    }

    func invalidate() {
        guard let session else { return }
        self.session = nil
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    // MARK: - Output processing (always on callbackQueue)

    private func handle(_ sampleBuffer: CMSampleBuffer, token: Int) {
        guard sampleBuffer.isValid, let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKey = !notSync

        // Emit avcC/hvcC whenever it appears or changes. It is normally attached to the
        // first keyframe; the client needs it before any media fragment.
        if let config = Self.decoderConfig(from: format, codec: codec), config != lastConfig {
            lastConfig = config
            onConfig?(config)
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return }
        var data = Data(count: length)
        let copyStatus = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == noErr else { return }

        onOutput?(token, data, isKey)
    }

    /// Extracts the decoder configuration record (avcC for H.264, hvcC for HEVC)
    /// without its box header.
    static func decoderConfig(from format: CMFormatDescription, codec: VideoCodec) -> Data? {
        if let atoms = CMFormatDescriptionGetExtension(
            format,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any] {
            if let data = atoms[codec.configBox] as? Data, !data.isEmpty { return data }
            if let data = atoms[codec.configBox] as? NSData, data.length > 0 { return data as Data }
        }
        guard codec == .h264 else { return nil } // HEVC hvcC is provided by VideoToolbox
        return avcC(from: format)
    }

    /// Extracts the avcC payload (the AVCDecoderConfigurationRecord without box header).
    static func avcC(from format: CMFormatDescription) -> Data? {
        // Fallback: build the record from the parameter sets VideoToolbox holds.
        var count = 0
        var nalHeaderLength: Int32 = 4
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil,
            parameterSetSizeOut: nil, parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: &nalHeaderLength
        ) == noErr, count > 0 else { return nil }

        var sps: [Data] = []
        var pps: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            ) == noErr, let pointer, size > 0 else { continue }
            let data = Data(bytes: pointer, count: size)
            switch data[0] & 0x1f {
            case 7: sps.append(data)
            case 8: pps.append(data)
            default: break
            }
        }
        guard let firstSPS = sps.first, firstSPS.count >= 4 else { return nil }

        var record = Data()
        record.append(1)                                   // configurationVersion
        record.append(firstSPS[1])                         // AVCProfileIndication
        record.append(firstSPS[2])                         // profile_compatibility
        record.append(firstSPS[3])                         // AVCLevelIndication
        record.append(0xFF)                                // reserved(6) + lengthSizeMinusOne(2) = 3
        record.append(0xE0 | UInt8(sps.count & 0x1F))      // reserved(3) + numOfSequenceParameterSets
        for item in sps {
            record.append(UInt8((item.count >> 8) & 0xFF))
            record.append(UInt8(item.count & 0xFF))
            record.append(item)
        }
        record.append(UInt8(pps.count & 0xFF))
        for item in pps {
            record.append(UInt8((item.count >> 8) & 0xFF))
            record.append(UInt8(item.count & 0xFF))
            record.append(item)
        }
        return record
    }

    /// RFC 6381 codec string from an avcC or hvcC decoder record (e.g.
    /// "avc1.640033" or "hvc1.1.6.L120.B0").
    static func codecString(decoderConfig: Data, codec: VideoCodec) -> String {
        if codec == .hevc { return hevcCodecString(hvcC: decoderConfig) }
        guard decoderConfig.count >= 4 else { return "avc1.42001f" }
        return String(format: "avc1.%02x%02x%02x", decoderConfig[1], decoderConfig[2], decoderConfig[3])
    }

    static func hevcCodecString(hvcC: Data) -> String {
        guard hvcC.count >= 13 else { return "hvc1.1.6.L93.B0" }
        let profileByte = hvcC[1]
        let space = Int((profileByte >> 6) & 0x03)
        let profileIDC = Int(profileByte & 0x1F)
        let tier = (profileByte & 0x20) != 0 ? "H" : "L"
        let compat = (UInt32(hvcC[2]) << 24) | (UInt32(hvcC[3]) << 16) |
                     (UInt32(hvcC[4]) << 8) | UInt32(hvcC[5])
        // RFC 6381 lists profile compatibility flags least-significant bit first.
        var reversed: UInt32 = 0
        for bit in 0..<32 where (compat & (UInt32(1) << UInt32(bit))) != 0 {
            reversed |= UInt32(1) << UInt32(31 - bit)
        }
        let level = Int(hvcC[12])
        var constraintBytes: [UInt8] = Array(hvcC[6..<12])
        while let last = constraintBytes.last, last == 0 { constraintBytes.removeLast() }
        let constraints = constraintBytes.isEmpty ? "" : "." +
            constraintBytes.map { String(format: "%02X", $0) }.joined()
        let spacePrefix = ["", "A", "B", "C"][Swift.min(space, 3)]
        return "hvc1.\(spacePrefix)\(profileIDC).\(String(reversed, radix: 16, uppercase: true))" +
               ".\(tier)\(level)\(constraints)"
    }
}
