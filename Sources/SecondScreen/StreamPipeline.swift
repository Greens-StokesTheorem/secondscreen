import Foundation
import CoreMedia
import CoreVideo

/// Video pipeline: ScreenCaptureKit frames → VideoToolbox H.264 → fMP4 → browsers.
///
/// Design (v2, optimized for CPU + latency):
/// - **Primed warm-anchor cache:** while nobody is watching, one keyframe plus
///   ~0.25 s of real P-frames is encoded and cached (15 frames at 60 fps). This burst
///   satisfies browser MediaSource startup-buffer requirements instantly, so a join
///   needs no encode wait and the first tap presents a frame immediately. The last
///   cached frame is the encoder's latest output, so subsequent live P-frames
///   reference a picture every started client already decoded.
/// - **Sparse idle streaming:** with browsers connected, frames are encoded when new
///   captured frames arrive (ScreenCaptureKit only delivers frames on change), paced
///   to at most `fps`. When the screen is static only a tiny P-frame heartbeat every
///   5 s is sent (keepalive text messages keep the browser watchdog happy), so
///   host and client sit at nearly zero CPU and bandwidth instead of encoding and
///   decoding 60 duplicate frames per second. Motion resumes full-rate encoding
///   immediately.
/// - **Serialized encoder queue:** VideoToolbox encode calls run on a dedicated serial
///   queue and outputs are re-ordered by token, so encoder jitter cannot block the
///   state machine and frames are always muxed in decode order.
/// - **Token-ordered outputs:** every encode carries a token and a mode (warm/live).
///   Outputs are processed strictly in submission order; stale live outputs from a
///   finished session are discarded, and the warm anchor resets the muxer timeline
///   to decode time zero so cached joins start at timestamp 0.
final class StreamPipeline {
    private enum EncodeMode {
        /// Frames of the idle anchor (keyframe + P frames primed to ~0.25 s of buffer).
        case warm
        case live
    }

    private enum LiveKind {
        /// A normal captured-frame encode.
        case normal
        /// An explicit forced keyframe requested by a viewer join/sync/drop recovery.
        case forcedKey
        /// A synthetic duplicate P-frame encoding the primed burst after a forced key.
        case burst
    }

    private struct LiveTokenInfo {
        let kind: LiveKind
        let generation: Int
    }

    private struct Output {
        let data: Data?
        let isKey: Bool
        let dropped: Bool
        let forcedKey: Bool
    }

    // userInitiated (not userInteractive): the pipeline should yield to WindowServer
    // and foreground UI on the main screen instead of competing for highest priority.
    private let queue = DispatchQueue(label: "com.autumn.secondscreen.pipeline", qos: .userInitiated)
    /// VideoToolbox encode calls run here. Encoding can block for milliseconds, so it
    /// must never stall the pacing/state queue.
    private let encodeQueue = DispatchQueue(label: "com.autumn.secondscreen.encode", qos: .userInitiated)
    private let config: Config
    private let muxer: FMP4Muxer

    // Callbacks (all invoked on `queue`).
    var onInit: ((Data) -> Void)?
    /// Init packet + the ordered frame packets of a primed warm anchor (key + P + cloned P frames)
    /// and the effective fps they were encoded at.
    var onCache: ((Data, [Data], Int) -> Void)?
    var onFrame: ((Data, Bool) -> Void)?
    /// Warm anchor cache was dropped (e.g. frame-rate change); StreamHub should not
    /// serve the old cached init/burst to new or passive clients.
    var onCacheInvalidated: (() -> Void)?

    // Encoder lifecycle.
    private var encoder: VideoEncoder?
    private var lastAvcC: Data?
    private var initPacket: Data?
    /// Current effective frame rate; mutable for in-process low-impact toggles.
    private var fps: Int
    private var minInterval: TimeInterval
    /// Bumped on every rate change so in-flight warm-anchor outputs from the previous
    /// rate are discarded instead of being mixed into the new anchor.
    private var rateGeneration = 0

    // Input / clients.
    private var stopped = false
    private var lastPixelBuffer: CVPixelBuffer?
    private var captureFrames = 0
    private var clientCount = 0

    // Warm anchor state (no active viewers).
    private var warmCacheValid = false
    private var warmInFlight = false
    private var warmRetryScheduled = false
    private var warmFailures = 0
    private var warmSamples: [(data: Data, isKey: Bool)] = []
    /// Anchor length: ~0.25 s of frames so browsers' MSE startup buffer requirements
    /// are met immediately (Chromium needs ≈0.2 s buffered before presenting).
    private var warmTargetFrames: Int {
        max(4, Int(ceil(0.25 * Double(fps))))
    }

    // Live streaming state.
    private var anchorReady = false
    private var pendingDirty = false
    private var dueNow = false
    private var forceKeyRequested = false
    private var liveInFlight = 0
    private var lastLiveEncode: CFAbsoluteTime = 0
    private var nextAllowedEncode: CFAbsoluteTime = 0
    private var workTimer: DispatchSourceTimer?
    /// P-frames still to submit for an explicit forced-key burst (after the key
    /// frame has been encoded successfully). Periodic VideoToolbox keyframes never
    /// set this; only requestKeyframe()/drop recovery arms it.
    private var burstPending = 0
    /// Set after a dropped live output: subsequent P-frames reference a picture
    /// clients did not receive, so they are discarded until a fresh key succeeds.
    private var discardLiveUntilKey = false
    /// Bumped on every idle -> live transition so stale outputs from an ended live
    /// session can never arm recovery/burst state in a new session.
    private var liveGeneration = 0

    // Token ordering.
    private struct TokenInfo {
        let mode: EncodeMode
        let generation: Int
    }
    private var nextEncodeToken = 0
    private var nextOutputToken = 0
    private var tokenStates: [Int: TokenInfo] = [:]
    private var liveTokens: [Int: LiveTokenInfo] = [:]
    private var outputBuffer: [Int: Output] = [:]

    // Stats.
    private var statStart = CFAbsoluteTimeGetCurrent()
    private var statFirstEncodeTime: CFAbsoluteTime = 0
    private var statCaptured = 0
    private var statSubmitted = 0
    private var statEncoded = 0
    private var statKeyframes = 0
    private var statBytes = 0
    private var statDroppedBaseline = 0

    /// With no screen changes, send a tiny P-frame heartbeat once every 5 s. Text
    /// keepalives keep the browser watchdog happy in between, so a static screen
    /// costs almost no encode/decode CPU or bandwidth.
    private let heartbeatInterval: TimeInterval = 5.0
    private let maxLiveInFlight = 3

    init(config: Config) {
        self.config = config
        self.fps = config.fps
        self.minInterval = 1.0 / Double(max(config.fps, 1))
        self.muxer = FMP4Muxer(width: config.streamPixelWidth, height: config.streamPixelHeight,
                               fps: config.fps, codec: config.effectiveVideoCodec)
    }

    deinit { stop() }

    // MARK: - Lifecycle

    /// Starts creating the VideoToolbox session asynchronously. Called before the
    /// virtual display is created so encoder setup (~200 ms) overlaps WindowServer
    /// display attach instead of adding to startup latency.
    func start() {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            do {
                let created = try VideoEncoder(
                    width: self.config.streamPixelWidth,
                    height: self.config.streamPixelHeight,
                    fps: self.config.fps,
                    bitrate: self.config.streamBitrate,
                    codec: self.config.effectiveVideoCodec,
                    callbackQueue: self.queue
                )
                created.onConfig = { [weak self] avcC in self?.handleConfig(avcC) }
                created.onOutput = { [weak self] token, data, isKey in
                    self?.handleOutput(token: token, data: data, isKey: isKey)
                }
                created.onDropped = { [weak self] token, forcedKey in
                    self?.handleDropped(token: token, forcedKey: forcedKey)
                }
                self.queue.async {
                    guard !self.stopped else { created.invalidate(); return }
                    self.encoder = created
                    // Serialize the current pipeline rate with any in-process rate
                    // change that arrived while the session was being created.
                    let target = self.fps
                    self.encodeQueue.async { created.updateFrameRate(target) }
                    self.evaluate()
                }
            } catch {
                Log.shared.error("encoder setup failed: \(error.localizedDescription)")
            }
        }
    }

    /// Called from ScreenCaptureKit's queue when a captured frame arrives.
    /// ScreenCaptureKit emits frames when content changes (plus an initial frame),
    /// so arrival is our change signal — no per-pixel comparison needed.
    func submit(_ pixelBuffer: CVPixelBuffer) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.captureFrames += 1
            self.statCaptured += 1
            self.lastPixelBuffer = pixelBuffer
            if self.captureFrames == 1 {
                Log.shared.info("first captured frame: \(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer))")
            }
            // Verbose per-capture logging is rate-limited; set --verbose to trace state.
            if self.config.verbose && (self.captureFrames <= 5 || self.captureFrames % 60 == 0) {
                Log.shared.info("pipeline: submit #\(self.captureFrames) clients=\(self.clientCount) anchor=\(self.anchorReady) warm=\(self.warmInFlight)")
            }
            if self.clientCount > 0 {
                if self.anchorReady && !self.warmInFlight {
                    self.pendingDirty = true
                }
                // Also covers a client that connected before the encoder or first
                // frame was ready: evaluate() starts the warm anchor as soon as both
                // exist.
                self.evaluate()
            } else if !self.warmCacheValid && !self.warmInFlight && self.encoder != nil {
                self.evaluate()
            }
        }
    }

    /// Number of *active* browsers (passive prewarming connections do not count).
    func setClientCount(_ count: Int) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let previous = self.clientCount
            guard previous != count else { return }
            self.clientCount = count

            if count > 0 {
                if previous == 0 {
                    // idle -> live
                    self.liveGeneration += 1
                    self.forceKeyRequested = false
                    self.burstPending = 0
                    self.discardLiveUntilKey = false
                    self.pendingDirty = true
                    self.dueNow = true
                    self.nextAllowedEncode = 0
                    self.liveInFlight = 0
                    self.anchorReady = self.warmCacheValid && !self.warmInFlight
                    Log.shared.info("live mode on (\(self.anchorReady ? "warm anchor ready" : "waiting for warm anchor"))")
                }
                self.evaluate()
            } else {
                // live -> idle: cancel the timer, discard the live anchor, and encode a
                // fresh final keyframe so the cached start is coherent with the encoder.
                self.cancelTimer()
                self.anchorReady = false
                self.pendingDirty = false
                self.dueNow = false
                self.forceKeyRequested = false
                self.burstPending = 0
                self.discardLiveUntilKey = false
                self.warmCacheValid = false
                if previous > 0 {
                    Log.shared.info("live mode off; re-anchoring warm cache")
                }
                self.evaluate()
            }
        }
    }

    /// Applies a same-geometry effective fps change in place. Updates live pacing,
    /// encoder/muxer rates, drops any old-rate cached/in-flight warm anchor (so burst
    /// durations never mix), and rebuilds the idle anchor at the new rate.
    /// Runs synchronously on `queue` (all work is non-blocking) so main-thread callers
    /// see pacing/muxer/encoder/log changes immediately instead of waiting on queue
    /// scheduling; encodeQueue invalidation/update remains async on its own serial queue.
    func updateFrameRate(_ newFPS: Int) {
        let target = max(1, newFPS)
        queue.sync {
            guard !stopped else { return }
            guard fps != target else { return }
            let oldFPS = self.fps
            self.fps = target
            self.minInterval = 1.0 / Double(target)
            // Subsequent fragments use the new per-sample duration while decodeTime
            // and sequence numbers keep counting from the current timeline.
            self.muxer.setFPS(target)

            // Bump the generation so any in-flight warm-fps output is stale, then
            // invalidate the cached anchor burst (it has old-rate durations).
            self.rateGeneration &+= 1
            let hadCached = self.warmCacheValid
            self.warmCacheValid = false
            let abortedWarm = self.warmInFlight
            if abortedWarm {
                self.warmInFlight = false
                self.warmSamples.removeAll(keepingCapacity: true)
            }

            Log.shared.info("pipeline frame rate → \(target) fps (was \(oldFPS) fps)")
            if let encoder = self.encoder {
                self.encodeQueue.async { encoder.updateFrameRate(target) }
            }

            // Re-arm live pacing for the new interval. Faster rates may send the next
            // dirty frame without waiting out the old (longer) interval.
            if self.lastLiveEncode > 0 {
                self.nextAllowedEncode = self.lastLiveEncode + self.minInterval
            } else {
                self.nextAllowedEncode = 0
            }
            self.cancelTimer()
            if hadCached || abortedWarm {
                Log.shared.info("warm anchor cache invalidated for \(target) fps" +
                                (abortedWarm ? " (in-flight anchor discarded)" : ""))
            }
            self.onCacheInvalidated?()
            self.evaluate()
        }
    }

    /// Next emitted frame should be a keyframe (browser joined mid-stream or fell behind).
    func requestKeyframe() {
        queue.async { [weak self] in
            guard let self, !self.stopped, self.clientCount > 0 else { return }
            if !self.anchorReady || self.warmInFlight {
                self.evaluate()
                return
            }
            self.forceKeyRequested = true
            self.pendingDirty = true
            self.dueNow = true
            self.evaluate()
        }
    }

    func stop() {
        queue.sync {
            guard !stopped else { return }
            stopped = true
            cancelTimer()
            let enc = encoder
            encoder = nil
            encodeQueue.async { enc?.invalidate() }
            lastPixelBuffer = nil
            tokenStates.removeAll()
            liveTokens.removeAll()
            outputBuffer.removeAll()
            burstPending = 0
            discardLiveUntilKey = false
        }
    }

    // MARK: - State machine (all on `queue`)

    private func evaluate() {
        guard !stopped else { return }
        let now = CFAbsoluteTimeGetCurrent()

        if clientCount <= 0 {
            // Idle: only make sure we have a valid warm anchor. No timer, no encodes
            // once the anchor exists, regardless of how much the idle screen changes.
            if !warmCacheValid && !warmInFlight, encoder != nil, lastPixelBuffer != nil {
                startWarmEncode()
            }
            return
        }

        guard encoder != nil, let pixelBuffer = lastPixelBuffer else {
            // Wait for encoder/first frame; evaluate() is called when they arrive.
            return
        }

        if !anchorReady || warmInFlight {
            if !warmInFlight {
                startWarmEncode()
            }
            return
        }

        guard liveInFlight < maxLiveInFlight else {
            // Outputs will call evaluate() as slots free up.
            return
        }

        // Explicit keyframe request (new viewer, sync, drop recovery): encode the
        // key first, cancel any pending P burst, and let the successful key output
        // arm a fresh primed burst (never send burst P-frames before that key).
        if forceKeyRequested {
            forceKeyRequested = false
            pendingDirty = false
            dueNow = false
            burstPending = 0
            encodeLive(pixelBuffer, forceKey: true, now: now, kind: .forcedKey)
            evaluate()
            return
        }

        // Primed burst P-frames after a successful forced key: encode as fast as the
        // in-flight limit allows using the newest captured frame, ignoring normal
        // capture pacing so a new viewer gets ~0.25 s of buffer immediately.
        if burstPending > 0 {
            burstPending -= 1
            encodeLive(pixelBuffer, forceKey: false, now: now, kind: .burst)
            evaluate()
            return
        }

        if pendingDirty && (dueNow || now >= nextAllowedEncode) {
            pendingDirty = false
            dueNow = false
            encodeLive(pixelBuffer, forceKey: false, now: now, kind: .normal)
            evaluate()
            return
        }

        let heartbeatDue = lastLiveEncode + heartbeatInterval
        if !pendingDirty && now >= heartbeatDue {
            encodeLive(pixelBuffer, forceKey: false, now: now, kind: .normal)
            evaluate()
            return
        }

        // Arm a single one-shot timer for the next thing that needs doing.
        var delay = heartbeatDue - now
        if pendingDirty {
            delay = min(delay, max(0, nextAllowedEncode - now))
        }
        if delay < 0.0005 { delay = 0.0005 }
        let timer = ensureTimer()
        timer.schedule(deadline: .now() + delay, repeating: .never, leeway: .milliseconds(1))
    }

    private func startWarmEncode() {
        guard !warmInFlight, let encoder, let pixelBuffer = lastPixelBuffer, !stopped else { return }
        warmInFlight = true
        warmSamples.removeAll(keepingCapacity: true)
        cancelTimer()
        let token = allocateToken(mode: .warm)
        statSubmitted += 1
        if config.verbose { Log.shared.info("pipeline: warm anchor start token=\(token) targetFrames=\(warmTargetFrames)") }
        encodeQueue.async {
            encoder.encode(pixelBuffer, forceKey: true, token: token)
        }
    }

    private func encodeLive(_ pixelBuffer: CVPixelBuffer, forceKey: Bool, now: CFAbsoluteTime,
                            kind: LiveKind = .normal) {
        guard let encoder else { return }
        let token = allocateToken(mode: .live)
        liveTokens[token] = LiveTokenInfo(kind: kind, generation: liveGeneration)
        liveInFlight += 1
        lastLiveEncode = now
        nextAllowedEncode = now + minInterval
        if statFirstEncodeTime == 0 {
            statStart = now
            statFirstEncodeTime = now
        }
        statSubmitted += 1
        if config.verbose {
            Log.shared.info("pipeline: live encode token=\(token) key=\(forceKey) kind=\(kind) dirty=\(pendingDirty) burstPending=\(burstPending)")
        }
        encodeQueue.async {
            encoder.encode(pixelBuffer, forceKey: forceKey, token: token)
        }
    }

    private func allocateToken(mode: EncodeMode) -> Int {
        let token = nextEncodeToken
        nextEncodeToken += 1
        tokenStates[token] = TokenInfo(mode: mode, generation: rateGeneration)
        return token
    }

    private func ensureTimer() -> DispatchSourceTimer {
        if let workTimer { return workTimer }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { [weak self] in self?.evaluate() }
        timer.resume()
        workTimer = timer
        return timer
    }

    private func cancelTimer() {
        workTimer?.cancel()
        workTimer = nil
    }

    // MARK: - Encoder callbacks (delivered on `queue`)

    private func handleConfig(_ avcC: Data) {
        lastAvcC = avcC
        let initSegment = muxer.initSegment(config: avcC)
        let codec = VideoEncoder.codecString(decoderConfig: avcC, codec: config.effectiveVideoCodec)
        let packet = Self.makeInitPacket(avcC: avcC, initSegment: initSegment, videoCodec: config.effectiveVideoCodec)
        initPacket = packet
        Log.shared.info("stream config: codec=\(codec), init segment \(initSegment.count) bytes")
        onInit?(packet)
    }

    private func handleOutput(token: Int, data: Data, isKey: Bool) {
        outputBuffer[token] = Output(data: data, isKey: isKey, dropped: false, forcedKey: false)
        drainOutputs()
    }

    private func handleDropped(token: Int, forcedKey: Bool) {
        outputBuffer[token] = Output(data: nil, isKey: false, dropped: true, forcedKey: forcedKey)
        drainOutputs()
    }

    private func drainOutputs() {
        while let output = outputBuffer.removeValue(forKey: nextOutputToken) {
            let token = nextOutputToken
            nextOutputToken += 1
            let info = tokenStates.removeValue(forKey: token) ??
                TokenInfo(mode: .live, generation: rateGeneration)
            process(token: token, mode: info.mode, generation: info.generation, output: output)
        }
    }

    private func process(token: Int, mode: EncodeMode, generation: Int, output: Output) {
        if config.verbose {
            Log.shared.info("pipeline: output token=\(token) mode=\(mode) dropped=\(output.dropped) key=\(output.isKey) bytes=\(output.data?.count ?? 0)")
        }
        switch mode {
        case .warm:
            guard generation == rateGeneration else {
                if config.verbose {
                    Log.shared.info("pipeline: discarded stale warm output token=\(token) generation=\(generation)")
                }
                return
            }
            guard !output.dropped, let data = output.data else {
                failWarm()
                return
            }
            if warmSamples.isEmpty && !output.isKey {
                failWarm()
                return
            }
            warmSamples.append((data: data, isKey: output.isKey))
            if warmSamples.count < warmTargetFrames {
                guard let encoder, let pixelBuffer = lastPixelBuffer else {
                    failWarm()
                    return
                }
                let token = allocateToken(mode: .warm)
                statSubmitted += 1
                encodeQueue.async {
                    encoder.encode(pixelBuffer, forceKey: false, token: token)
                }
            } else {
                let samples = warmSamples
                warmSamples.removeAll(keepingCapacity: true)
                warmInFlight = false
                finishWarmAnchor(samples: samples)
            }

        case .live:
            liveInFlight = max(0, liveInFlight - 1)
            let info = liveTokens.removeValue(forKey: token)
            let kind = info?.kind ?? .normal
            let currentSession = clientCount > 0 && anchorReady && !warmInFlight &&
                (info == nil || info?.generation == liveGeneration)
            guard currentSession else {
                if config.verbose {
                    Log.shared.info("pipeline: discarded stale live output token=\(token) kind=\(kind) clients=\(clientCount) anchor=\(anchorReady) warm=\(warmInFlight)")
                }
                evaluate()
                return
            }
            if config.verbose {
                Log.shared.info("pipeline: live output token=\(token) kind=\(kind) dropped=\(output.dropped) key=\(output.isKey)")
            }
            guard !output.dropped, let data = output.data else {
                // A dropped live output breaks reference coherence for everything after
                // it. Never submit burst P-frames before a successful key: discard
                // until a fresh forced keyframe succeeds, then build a new burst.
                burstPending = 0
                discardLiveUntilKey = true
                retryLiveKey(after: 0.03)
                return
            }
            if discardLiveUntilKey {
                guard kind == .forcedKey, output.isKey else {
                    if config.verbose {
                        Log.shared.info("pipeline: discarding live token=\(token) until recovery key")
                    }
                    evaluate()
                    return
                }
                discardLiveUntilKey = false
            }
            if kind == .forcedKey {
                guard output.isKey else {
                    // Forced encode did not produce a sync frame; retry it.
                    burstPending = 0
                    discardLiveUntilKey = true
                    retryLiveKey(after: 0.03)
                    return
                }
                emitLiveFrame(data: data, isKey: true)
                // The key is a valid sync point for new viewers; follow it with
                // P-frames up to the warm-anchor target (~0.25 s) for all clients.
                burstPending = max(0, warmTargetFrames - 1)
                evaluate()
                return
            }
            emitLiveFrame(data: data, isKey: output.isKey)
            evaluate()
        }
    }

    /// Retries an explicit forced keyframe after a short delay (same 30 ms retry
    /// semantics as the previous forced-key drop path).
    private func retryLiveKey(after delay: TimeInterval) {
        guard !stopped, clientCount > 0 else { return }
        forceKeyRequested = true
        pendingDirty = true
        dueNow = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped, self.clientCount > 0 else { return }
            self.evaluate()
        }
    }

    private func failWarm() {
        warmSamples.removeAll(keepingCapacity: true)
        warmInFlight = false
        retryWarm()
    }

    private func finishWarmAnchor(samples: [(data: Data, isKey: Bool)]) {
        guard let avcC = lastAvcC else { failWarm(); return }
        // Reset the muxer timeline so the cached burst starts at decode time zero.
        let initSegment = muxer.initSegment(config: avcC)
        let newInit = Self.makeInitPacket(avcC: avcC, initSegment: initSegment,
                                          videoCodec: config.effectiveVideoCodec)
        initPacket = newInit

        // Prime the browser's MSE buffer (~0.25 s) with real consecutive encoded
        // frames. Chromium will not present a live MSE stream until roughly 0.2 s
        // is buffered; serving this burst with the cached anchor makes first frame
        // presentation instant even when the idle stream is otherwise sparse.
        var frames: [Data] = []
        frames.reserveCapacity(samples.count)
        for sample in samples {
            let segment = muxer.mediaSegment(sample: sample.data, isKey: sample.isKey)
            frames.append(Self.makeFramePacket(segment: segment, isKey: sample.isKey))
        }

        warmCacheValid = true
        warmFailures = 0
        onCache?(newInit, frames, fps)

        if clientCount > 0 {
            // A browser joined while the anchor was being encoded; start live now.
            anchorReady = true
            pendingDirty = true
            dueNow = true
            nextAllowedEncode = 0
            evaluate()
        }
    }

    private static func makeFramePacket(segment: Data, isKey: Bool) -> Data {
        var packet = Data(capacity: 2 + segment.count)
        packet.append(0x03)
        packet.append(isKey ? 1 : 0)
        packet.append(segment)
        return packet
    }

    private func emitLiveFrame(data: Data, isKey: Bool) {
        let segment = muxer.mediaSegment(sample: data, isKey: isKey)
        var packet = Data(capacity: 2 + segment.count)
        packet.append(0x03)
        packet.append(isKey ? 1 : 0)
        packet.append(segment)
        statEncoded += 1
        statBytes += packet.count
        if isKey { statKeyframes += 1 }
        onFrame?(packet, isKey)
        logStatsIfDue()
    }

    private func retryWarm() {
        warmSamples.removeAll(keepingCapacity: true)
        guard !warmRetryScheduled, !stopped else { return }
        warmFailures = min(warmFailures + 1, 6)
        let delay = min(1.0, 0.02 * pow(2.0, Double(warmFailures - 1)))
        warmRetryScheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.stopped else { return }
            self.warmRetryScheduled = false
            self.evaluate()
        }
    }

    private static func makeInitPacket(avcC: Data, initSegment: Data, videoCodec: VideoCodec) -> Data {
        let codec = VideoEncoder.codecString(decoderConfig: avcC, codec: videoCodec)
        var packet = Data(capacity: 2 + codec.utf8.count + initSegment.count)
        packet.append(0x02)
        packet.append(UInt8(codec.utf8.count))
        packet.append(contentsOf: Array(codec.utf8))
        packet.append(initSegment)
        return packet
    }

    // MARK: - Stats

    private func logStatsIfDue() {
        let now = CFAbsoluteTimeGetCurrent()
        guard statFirstEncodeTime > 0, now - statStart >= 10 else { return }
        let active = max(0.001, now - statFirstEncodeTime)
        let mbps = Double(statBytes) * 8.0 / active / 1_000_000.0
        let fps = Double(statEncoded) / active
        let dropped = (encoder?.droppedFrames ?? 0) - statDroppedBaseline
        Log.shared.info(String(format: "[pipeline] captured=%d submitted=%d encoded=%d dropped=%d keyframes=%d avg=%.2f Mb/s (%.1f fps over %.1fs active)",
                               statCaptured, statSubmitted, statEncoded, dropped, statKeyframes, mbps, fps, active))
        resetStats(at: now)
    }

    private func resetStats(at now: CFAbsoluteTime) {
        statStart = now
        statFirstEncodeTime = 0
        statCaptured = 0
        statSubmitted = 0
        statEncoded = 0
        statKeyframes = 0
        statBytes = 0
        statDroppedBaseline = encoder?.droppedFrames ?? 0
    }
}
