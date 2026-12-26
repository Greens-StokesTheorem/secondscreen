import Foundation
import Network

/// Geometry reported by a browser page: panel size in CSS pixels + devicePixelRatio.
struct ScreenGeometry: Equatable {
    let width: Int
    let height: Int
    let dpr: Double
}

/// Serves the viewer page over plain HTTP (the page can ask for the access code) and
/// streams fMP4 packets to browsers over WebSocket after the join authenticates. Both
/// listeners bind to the IPv4 wildcard, so the page works via the LAN address and via
/// the Mac's Tailscale address.
///
/// Protocol highlights (v2):
/// - A browser may join in **passive** mode (`"passive":true`) to preload the cached
///   init + keyframe before the user taps (zero perceived response time, no live
///   encoding yet), then send `{"type":"activate"}` when the user taps.
/// - New active viewers normally receive the cached **warm anchor** (init + keyframe
///   at decode time 0) instantly instead of waiting 20–150 ms for a fresh keyframe.
/// - Only active viewers count for live encoding; passive clients and disconnected
///   pages cost no stream CPU.
final class StreamHub {
    private final class Client {
        let id = UUID()
        let connection: NWConnection
        let address: String
        let connectedAt = Date()
        var authenticated = false
        /// Counted in the active viewer count and receives live media frames.
        var active = false
        /// Has received an init + keyframe pair for its current MediaSource.
        var started = false
        /// Waiting for the next keyframe before P-frames can be delivered.
        var needsKey = true
        /// Idle warm-anchor version this client has already received (-1 if none/live).
        var anchorVersion = -1
        var inFlight = 0
        var lastHeard = Date()
        var framesSent = 0
        var framesDropped = 0
        var bytesSent = 0
        var userAgent = ""
        var viewport = ""
        var geometry: ScreenGeometry?
        var lastClientStatsLog = Date.distantPast
        var removed = false

        init(connection: NWConnection, address: String) {
            self.connection = connection
            self.address = address
        }
    }

    private static let maxInFlight = 3

    /// ~0.25 s of frames, matching StreamPipeline's warm-anchor target.
    private var warmTargetFrames: Int {
        max(4, Int(ceil(0.25 * Double(snapshotFPS()))))
    }
    /// Rolling live burst cap (~0.5 s of media). Once exceeded the cache is
    /// invalidated until the next keyframe starts a fresh burst.
    private var liveBurstCapFrames: Int {
        max(8, Int(ceil(0.5 * Double(snapshotFPS()))))
    }
    // `hello` fps is updated immediately from main on an in-place rate change; the
    // lock avoids waiting on the server queue while frames/messages are in flight.
    private let config: Config
    private let rateLock = NSLock()
    private var currentFPS: Int
    private let queue = DispatchQueue(label: "com.autumn.secondscreen.server", qos: .userInitiated)
    private let httpPort: UInt16
    private let wsPort: UInt16
    private let accessCode: String?
    private let page: Data

    private var httpListener: NWListener?
    private var wsListener: NWListener?
    private var pingTimer: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var clients: [UUID: Client] = [:]

    /// Latest init segment (for mid-stream joins and config updates).
    private var initPacket: Data?
    /// Warm anchor made by the pipeline while idle: init + keyframe with decode time 0.
    private var cachedInit: Data?
    /// Primed anchor frames: keyframe + P-frame + cloned P-frames (~0.3 s buffer).
    private var cachedFrames: [Data]?
    /// Version of the idle warm anchor cache (bumped on every handleCache).
    private var anchorVersion = 0
    /// Rolling keyframe-anchored burst derived from live frames: seeds from the
    /// idle warm anchor, resets on every keyframe, and accumulates P-frames up to
    /// liveBurstCapFrames. Lets a viewer joining an already-live stream start
    /// instantly with a coherent ~0.25 s burst instead of waiting for heartbeats.
    private var liveBurst: [Data]?
    /// Effective fps the cached warm anchor was encoded at (nil when no cache).
    private var cachedFPS: Int?

    private let countLock = NSLock()
    private var activeCount = 0
    private let powerAssertion = PowerAssertion()

    /// Called (on the server queue) when a browser needs a keyframe.
    var onKeyframeRequest: (() -> Void)?
    /// Called (on the server queue) when the number of active viewers changes.
    var onClientCountChanged: ((Int) -> Void)?
    /// Called (on the server queue) with a sole viewer's reported panel geometry.
    /// `passive` is true for a not-yet-active page (prewarm/background geometry).
    /// Return true if the host is reconfiguring (the connection will close soon).
    var onGeometryCheck: ((_ width: Int, _ height: Int, _ dpr: Double, _ passive: Bool) -> Bool)?
    /// Called (on the server queue) once when a page cannot decode the current
    /// HEVC stream and the host is in `--codec auto` mode.
    var onCodecFallback: (() -> Void)?
    private var codecFallbackRequested = false

    init(config: Config, page: Data) {
        self.config = config
        self.currentFPS = config.fps
        self.httpPort = config.httpPort
        self.wsPort = config.wsPort
        self.accessCode = config.accessCode
        self.page = page
    }

    /// Thread-safe snapshot for the menu bar's initial state.
    func activeClientCount() -> Int {
        countLock.lock()
        defer { countLock.unlock() }
        return activeCount
    }

    private func snapshotFPS() -> Int {
        rateLock.lock()
        defer { rateLock.unlock() }
        return currentFPS
    }

    /// Updates the effective frame rate reported to joining browsers immediately
    /// (without blocking the caller on the server queue). Active connections, their
    /// init segment and live timeline are untouched; old-rate warm cache entries are
    /// rejected by their recorded fps and dropped asynchronously.
    func updateFPS(_ fps: Int) {
        let clamped = max(1, fps)
        rateLock.lock()
        let changed = currentFPS != clamped
        if changed { currentFPS = clamped }
        rateLock.unlock()
        guard changed else { return }
        let active = activeClientCount()
        Log.shared.info("stream server frame rate → \(clamped) fps (hello updated; \(active) active viewer(s) unchanged)")
        queue.async { [weak self] in
            self?.invalidateCacheLocked(reason: "frame rate → \(clamped) fps")
        }
    }

    /// Drops the cached warm anchor (init + primed burst) without touching active
    /// viewers. Called by the pipeline whenever its cached anchor is invalidated.
    func invalidateCache(reason: String = "pipeline cache invalidation") {
        queue.async { [weak self] in
            guard let self else { return }
            self.invalidateCacheLocked(reason: reason)
        }
    }

    private func invalidateCacheLocked(reason: String) {
        let hadCache = cachedInit != nil || cachedFrames != nil || liveBurst != nil
        cachedInit = nil
        cachedFrames = nil
        cachedFPS = nil
        liveBurst = nil
        if hadCache {
            Log.shared.info("cached warm anchor cleared (\(reason))")
        }
    }

    /// Returns the cached warm anchor only if it was encoded at the current
    /// effective fps; stale entries (before async invalidation runs) are cleared
    /// and never served to passive/new clients.
    private func validCachedAnchor() -> (initPacket: Data, frames: [Data])? {
        guard let cInit = cachedInit, let cFrames = cachedFrames else { return nil }
        guard cachedFPS == snapshotFPS() else {
            cachedInit = nil
            cachedFrames = nil
            cachedFPS = nil
            return nil
        }
        return (cInit, cFrames)
    }

    // MARK: - Lifecycle

    func start() throws {
        let http = try makeHTTPListener()
        let ws = try makeWSListener()
        httpListener = http
        wsListener = ws
        http.start(queue: queue)
        ws.start(queue: queue)

        let ping = DispatchSource.makeTimerSource(queue: queue)
        ping.schedule(deadline: .now() + 2, repeating: 2)
        ping.setEventHandler { [weak self] in self?.heartbeat() }
        ping.resume()
        pingTimer = ping

        let stats = DispatchSource.makeTimerSource(queue: queue)
        stats.schedule(deadline: .now() + 10, repeating: 10)
        stats.setEventHandler { [weak self] in self?.logStats() }
        stats.resume()
        statsTimer = stats
        Log.shared.info("listening: HTTP :\(httpPort), WebSocket :\(wsPort)")
    }

    func stop() {
        queue.sync {
            pingTimer?.cancel(); pingTimer = nil
            statsTimer?.cancel(); statsTimer = nil
            httpListener?.cancel(); httpListener = nil
            wsListener?.cancel(); wsListener = nil
            for client in clients.values {
                client.removed = true
                client.connection.cancel()
            }
            clients.removeAll()
            cachedInit = nil
            cachedFrames = nil
            liveBurst = nil
            cachedFPS = nil
            initPacket = nil
            updateActiveCount(0, forceNotify: true)
        }
    }

    // MARK: - Listeners

    private func makeHTTPListener() throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        // Force IPv4. NWListener's default dual-stack socket did not accept connections
        // to the Tailscale utun address on this Mac.
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        guard let port = NWEndpoint.Port(rawValue: httpPort) else {
            throw NSError(domain: "SecondScreen.StreamHub", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP port \(httpPort)"])
        }
        let listener = try NWListener(using: parameters, on: port)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleHTTP(connection)
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                Log.shared.error("HTTP listener on port \(port.rawValue) failed: \(error.localizedDescription)")
            }
        }
        return listener
    }

    private func makeWSListener() throws -> NWListener {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        guard let port = NWEndpoint.Port(rawValue: wsPort) else {
            throw NSError(domain: "SecondScreen.StreamHub", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid WebSocket port \(wsPort)"])
        }
        let listener = try NWListener(using: parameters, on: port)
        listener.newConnectionHandler = { [weak self] connection in
            self?.handleWebSocket(connection)
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                Log.shared.error("WebSocket listener on port \(port.rawValue) failed: \(error.localizedDescription)")
            }
        }
        return listener
    }

    // MARK: - HTTP

    private func handleHTTP(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, error in
            guard let self else { connection.cancel(); return }
            guard error == nil, let data,
                  let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            let firstLine = request.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "GET"
            let target = parts.count > 1 ? String(parts[1]) : "/"

            let components = URLComponents(string: "http://localhost\(target)")
            let path = components?.path ?? "/"

            let response: Data
            if path == "/healthz" {
                response = Self.httpResponse(status: "200 OK", type: "text/plain; charset=utf-8",
                                             body: Data("ok \(config.pointWidth)x\(config.pointHeight)@\(config.scale)\n".utf8),
                                             method: method)
            } else if path == "/" || path == "/index.html" {
                // The page itself is not secret: it asks for the access code (or accepts
                // ?k=code for old bookmarks); the WebSocket join enforces the code.
                response = Self.httpResponse(status: "200 OK", type: "text/html; charset=utf-8",
                                             body: self.page, method: method)
            } else if path == "/favicon.ico" {
                response = Self.httpResponse(status: "204 No Content", type: "text/plain",
                                             body: Data(), method: method)
            } else {
                response = Self.httpResponse(status: "404 Not Found", type: "text/plain; charset=utf-8",
                                             body: Data("Not found\n".utf8), method: method)
            }
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static func httpResponse(status: String, type: String, body: Data, method: String) -> Data {
        let header = "HTTP/1.1 \(status)\r\n" +
            "Content-Type: \(type)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "X-Content-Type-Options: nosniff\r\n" +
            "Referrer-Policy: no-referrer\r\n" +
            "Connection: close\r\n\r\n"
        var data = Data(header.utf8)
        if method != "HEAD" { data.append(body) }
        return data
    }

    // MARK: - WebSocket

    private func handleWebSocket(_ connection: NWConnection) {
        let client = Client(connection: connection, address: Self.describe(connection.endpoint))
        clients[client.id] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let self, let client else { return }
            switch state {
            case .ready:
                self.receive(on: client)
            case .failed:
                connection.cancel()
            case .cancelled:
                self.remove(client)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func remove(_ client: Client) {
        guard !client.removed else { return }
        client.removed = true
        clients.removeValue(forKey: client.id)
        guard client.active else { return }
        client.active = false
        let newCount = max(0, activeCount - 1)
        if newCount == 0 {
            // The next idle anchor will refresh the cache; never serve the old one.
            cachedInit = nil
            cachedFrames = nil
            liveBurst = nil
            cachedFPS = nil
        }
        Log.shared.info("client left \(client.address) — \(newCount) active")
        updateActiveCount(newCount)
    }

    private func receive(on client: Client) {
        client.connection.receiveMessage { [weak self, weak client] data, context, _, error in
            guard let self, let client, !client.removed else { return }
            client.lastHeard = Date()
            if error != nil {
                client.connection.cancel()
                return
            }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if let metadata {
                switch metadata.opcode {
                case .close:
                    client.connection.cancel()
                    return
                case .ping, .pong:
                    break
                case .text, .binary:
                    if let data, let text = String(data: data, encoding: .utf8) {
                        self.handleText(text, from: client)
                    }
                default:
                    break
                }
            }
            self.receive(on: client)
        }
    }

    private func handleText(_ text: String, from client: Client) {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let type = object["type"] as? String else { return }

        switch type {
        case "join":
            guard !client.authenticated else { return }
            let code = object["code"] as? String ?? ""
            if let expected = accessCode, code != expected {
                Log.shared.warn("WebSocket auth failed from \(client.address)")
                send(text: ["type": "error", "message": "Invalid access code"], to: client)
                queue.asyncAfter(deadline: .now() + 0.3) { [weak client] in
                    client?.connection.cancel()
                }
                return
            }
            client.authenticated = true
            client.userAgent = object["ua"] as? String ?? ""
            let vw = (object["width"] as? NSNumber)?.intValue ?? 0
            let vh = (object["height"] as? NSNumber)?.intValue ?? 0
            let dpr = (object["dpr"] as? NSNumber)?.doubleValue ?? 1
            client.viewport = "\(vw)x\(vh)@\(dpr)x"
            client.geometry = parseGeometry(object)
            let passive = (object["passive"] as? Bool) ?? false

            send(text: [
                "type": "hello",
                "name": config.displayName,
                "width": config.streamPixelWidth,
                "height": config.streamPixelHeight,
                "fps": snapshotFPS(),
                "accessCodeRequired": accessCode != nil,
                "codec": config.effectiveVideoCodec.rawValue,
                "autoCodec": config.codecMode == .auto,
            ], to: client)

            // Auto-fit: when no active viewer is using the current geometry, let this
            // page's panel size drive a display reconfiguration. Passive pages only get
            // one refit per launch lineage so two idle pages cannot restart-ping-pong.
            if activeCount == 0, let g = client.geometry,
               onGeometryCheck?(g.width, g.height, g.dpr, passive) == true {
                Log.shared.info("client \(client.address) reported panel \(g.width)x\(g.height)@\(g.dpr)x — re-fitting display")
                return
            }

            if passive {
                // Prewarm only: never count as a viewer and never start live
                // encoding. While live, deliver the rolling live burst (not the
                // stale idle anchor); while idle, deliver the current warm anchor
                // only if it matches the active frame rate.
                if activeCount > 0 {
                    if let initData = initPacket, let burst = validLiveBurst() {
                        sendCachedStart(init: initData, frames: burst, to: client)
                        Log.shared.info("client prewarming \(client.address) \(client.viewport) (live burst sent)")
                    } else {
                        Log.shared.info("client prewarming \(client.address) \(client.viewport) (waiting for live burst)")
                    }
                } else {
                    let cached = validCachedAnchor()
                    if let c = cached {
                        sendCachedStart(init: c.initPacket, frames: c.frames, to: client, anchorVersion: anchorVersion)
                    }
                    Log.shared.info("client prewarming \(client.address) \(client.viewport)\(cached != nil ? " (cache sent)" : "")")
                }
                return
            }
            Log.shared.info("client joining \(client.address) \(client.viewport)")
            activate(client)

        case "activate":
            guard client.authenticated, !client.active else { return }
            activate(client)

        case "geometry":
            guard client.authenticated, let g = parseGeometry(object) else { return }
            client.geometry = g
            let soleViewer = (client.active && activeCount == 1) || (!client.active && activeCount == 0)
            guard soleViewer else { return }
            if onGeometryCheck?(g.width, g.height, g.dpr, !client.active) == true {
                Log.shared.info("client \(client.address) rotated/resized to \(g.width)x\(g.height)@\(g.dpr)x — re-fitting display")
            }

        case "sync":
            guard client.active else { return }
            client.needsKey = true
            if client.inFlight == 0 { requestKeyframe() }

        case "fallback":
            guard client.authenticated, config.codecMode == .auto, !codecFallbackRequested else { return }
            codecFallbackRequested = true
            Log.shared.warn("client \(client.address) cannot decode \(config.effectiveVideoCodec.displayName); falling back to H.264")
            onCodecFallback?()

        case "stats":
            guard client.active else { return }
            let now = Date()
            if config.verbose || now.timeIntervalSince(client.lastClientStatsLog) >= 5 {
                client.lastClientStatsLog = now
                let fps = (object["fps"] as? NSNumber)?.doubleValue ?? 0
                let mbps = (object["mbps"] as? NSNumber)?.doubleValue ?? 0
                let lag = (object["lag"] as? NSNumber)?.doubleValue ?? 0
                let buffered = (object["buffered"] as? NSNumber)?.doubleValue ?? 0
                Log.shared.info(String(format: "browser stats \(client.address): %.1f fps, %.2f Mb/s, lag %.0f ms, buffered %.2f s",
                                       fps, mbps, lag * 1000, buffered))
            }

        case "log":
            let message = object["message"] as? String ?? ""
            let level = object["level"] as? String ?? "info"
            if level == "error" {
                Log.shared.error("browser [\(client.address)]: \(message)")
            } else if config.verbose {
                Log.shared.info("browser [\(client.address)]: \(message)")
            }

        default:
            break
        }
    }

    /// Parses a browser-reported panel geometry object.
    private func parseGeometry(_ object: [String: Any]) -> ScreenGeometry? {
        guard let raw = object["geometry"] as? [String: Any],
              let width = (raw["width"] as? NSNumber)?.intValue,
              let height = (raw["height"] as? NSNumber)?.intValue,
              let dpr = (raw["dpr"] as? NSNumber)?.doubleValue,
              width > 0, height > 0, dpr > 0 else { return nil }
        return ScreenGeometry(width: width, height: height, dpr: dpr)
    }

    /// Promotes an authenticated client to an active viewer.
    private func activate(_ client: Client) {
        guard !client.active else { return }
        // A passive page may have been rotated/resized before the tap; check once more
        // before it becomes the sole active viewer. This is an active request: it may
        // refit even if the passive auto-fit budget was already spent.
        if activeCount == 0, let g = client.geometry,
           onGeometryCheck?(g.width, g.height, g.dpr, false) == true {
            Log.shared.info("client \(client.address) activation with new geometry \(g.width)x\(g.height)@\(g.dpr)x — re-fitting display")
            return
        }
        let activeBefore = activeCount
        client.active = true

        if activeBefore == 0 {
            // First viewer: the pipeline is idle and its cached anchor is valid.
            if let cached = validCachedAnchor() {
                if !client.started || client.anchorVersion != anchorVersion {
                    sendCachedStart(init: cached.initPacket, frames: cached.frames, to: client, anchorVersion: anchorVersion)
                }
                client.needsKey = false
            } else {
                // Anchor is still being produced (startup or right after last viewer
                // left); handleCache() will deliver init + key as soon as it is ready.
                client.started = false
                client.needsKey = true
            }
        } else {
            // Existing live stream: if the rolling live burst is valid, start this
            // viewer from it immediately (no keyframe wait). Otherwise send the
            // latest init and wait for a fresh primed forced-key burst.
            if let initData = initPacket, let burst = validLiveBurst() {
                sendCachedStart(init: initData, frames: burst, to: client)
            } else {
                if let initPacket {
                    sendRaw(initPacket, to: client, count: false)
                    client.started = true
                } else {
                    client.started = false
                }
                client.needsKey = true
            }
        }

        let newCount = activeBefore + 1
        updateActiveCount(newCount)
        let waitText = !client.started ? " (waiting for anchor)" : (client.needsKey ? " (waiting for keyframe)" : "")
        Log.shared.info("client active \(client.address) \(client.viewport) — \(newCount) active" + waitText)
        if activeBefore > 0 && client.needsKey {
            requestKeyframe()
        }
    }

    // MARK: - Pipeline input

    /// Latest init segment from a config (re)emission.
    func handleInit(_ packet: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            self.initPacket = packet
            // A new init resets the muxer timeline/config; any previously cached
            // live burst is no longer coherent.
            self.liveBurst = nil
            var resetAny = false
            for client in self.clients.values where client.authenticated && client.active && client.started && !client.removed {
                self.sendRaw(packet, to: client, count: false)
                client.needsKey = true
                resetAny = true
            }
            if resetAny { self.requestKeyframe() }
        }
    }

    /// A fresh warm anchor (init + primed key/P frame burst starting at decode time 0).
    func handleCache(initPacket: Data, frames: [Data], fps: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.cachedInit = initPacket
            self.cachedFrames = frames
            self.cachedFPS = fps
            self.initPacket = initPacket
            self.anchorVersion += 1
            // The first live frame continues this anchor's muxer timeline, so seed
            // the rolling live burst from it.
            self.liveBurst = frames
            let version = self.anchorVersion
            var delivered = 0
            for client in self.clients.values where client.authenticated && !client.removed {
                // Passive preloaders get the new anchor too, and any active viewer
                // still waiting for its anchor/key gets started here.
                if !client.active || !client.started || client.needsKey {
                    self.sendCachedStart(init: initPacket, frames: frames, to: client,
                                         anchorVersion: version)
                    delivered += 1
                }
            }
            let frameBytes = frames.reduce(0) { $0 + $1.count }
            Log.shared.info("warm anchor cached (init \(initPacket.count) B + \(frames.count) primed frames \(frameBytes) B)" +
                            (delivered > 0 ? ", delivered to \(delivered) waiting client(s)" : ""))
        }
    }

    /// Sends the cached init + primed frame burst in order and marks the client started.
    private func sendCachedStart(init initPacket: Data, frames: [Data], to client: Client,
                                 anchorVersion version: Int? = nil) {
        guard !client.removed else { return }
        sendRaw(initPacket, to: client, count: false)
        for frame in frames {
            sendRaw(frame, to: client, count: false)
        }
        client.started = true
        client.needsKey = false
        client.anchorVersion = version ?? -1
    }

    /// Returns the rolling live burst if it is long enough (~0.25 s) and starts
    /// with a keyframe.
    private func validLiveBurst() -> [Data]? {
        guard activeCount > 0, let burst = liveBurst, burst.count >= warmTargetFrames,
              let first = burst.first, first.count >= 2,
              first[0] == 0x03, first[1] == 1 else { return nil }
        return burst
    }

    func handleFrame(_ packet: Data, isKey: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.activeCount > 0 {
                if isKey {
                    // Every keyframe (forced or periodic) is a new random-access
                    // point: restart the rolling burst here.
                    self.liveBurst = [packet]
                } else if var burst = self.liveBurst {
                    if burst.count >= self.liveBurstCapFrames {
                        // Too long to serve as a ~0.25 s start burst. Wait for the
                        // next keyframe rather than serving a stale/partial tail.
                        self.liveBurst = nil
                    } else {
                        burst.append(packet)
                        self.liveBurst = burst
                    }
                }
            }
            guard !self.clients.isEmpty else { return }
            for client in self.clients.values where client.authenticated && client.active && client.started && !client.removed {
                if client.needsKey && !isKey { continue }
                if client.inFlight >= Self.maxInFlight {
                    client.needsKey = true
                    client.framesDropped += 1
                    continue
                }
                if isKey { client.needsKey = false }
                self.sendRaw(packet, to: client, count: true)
            }
        }
    }

    // MARK: - Sending

    private func requestKeyframe() {
        onKeyframeRequest?()
    }

    private func updateActiveCount(_ value: Int, forceNotify: Bool = false) {
        countLock.lock()
        let previous = activeCount
        activeCount = value
        countLock.unlock()
        if previous != 0 || value != 0 {
            powerAssertion.setActive(value > 0)
        }
        if forceNotify || previous != value {
            onClientCountChanged?(value)
        }
    }

    private func sendRaw(_ data: Data, to client: Client, count: Bool) {
        guard !client.removed else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "binary", metadata: [metadata])
        if count {
            client.inFlight += 1
            client.framesSent += 1
            client.bytesSent += data.count
        }
        client.connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self, weak client] error in
            guard let self, let client else { return }
            if error != nil {
                client.connection.cancel()
                return
            }
            if count {
                client.inFlight = max(0, client.inFlight - 1)
                if client.needsKey && client.inFlight == 0 && client.active && client.started && !client.removed {
                    self.requestKeyframe()
                }
            }
        })
    }

    private func send(text object: [String: Any], to client: Client) {
        guard !client.removed,
              let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        client.connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    // MARK: - Timers

    private func heartbeat() {
        let now = Date()
        let empty = Data()
        for client in clients.values where !client.removed {
            if now.timeIntervalSince(client.lastHeard) > 8 {
                Log.shared.warn("closing idle client \(client.address)")
                client.connection.cancel()
                continue
            }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
            let context = NWConnection.ContentContext(identifier: "ping", metadata: [metadata])
            client.connection.send(content: empty, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
            // Application-level keepalive: browser JS cannot observe protocol ping
            // frames, so this keeps the page's 6 s stream watchdog satisfied during
            // static-screen stretches when no media frames are being produced.
            if client.authenticated {
                send(text: ["type": "keepalive"], to: client)
            }
        }
    }

    private func logStats() {
        let active = clients.values.filter { $0.active && !$0.removed }
        let passive = clients.values.filter { $0.authenticated && !$0.active && !$0.removed }.count
        guard !active.isEmpty || passive > 0 else { return }
        let frames = active.reduce(0) { $0 + $1.framesSent }
        let dropped = active.reduce(0) { $0 + $1.framesDropped }
        let bytes = active.reduce(0) { $0 + $1.bytesSent }
        Log.shared.info(String(format: "[server] active=%d passive=%d frames_sent=%d dropped=%d sent=%.2f MB",
                               active.count, passive, frames, dropped, Double(bytes) / 1_000_000.0))
    }

    private static func describe(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, let port):
            var text = "\(host)"
            if text.hasPrefix("::ffff:") { text.removeFirst(7) }
            if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
            return "\(text):\(port)"
        default:
            return "\(endpoint)"
        }
    }
}
