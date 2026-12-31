import Darwin
import Foundation
import FugueRPCWire
import FugueServerSettingsKit

/// Transport-agnostic client for `fugue-server` speaking the unified 12-byte binary protocol
/// over either:
/// - a Unix Domain Socket: this Mac's server (`/tmp/fugue-<uid>/server.sock`), a remote host saved
///   as a socket path, or an SSH host's server forwarded to a local socket (`DeckSSHTunnel`), or
/// - Remote WebSocket (`ws(s)://host:port/v1/ws?token=...`, or a relay) for Linux/Windows Devboxes.
public final class DeckServerClient: @unchecked Sendable {
    public let host: DeckHostConfig

    private let lock = NSLock()
    private var connected = false
    private var nextRpcID = 1
    private var nextStreamID: UInt32 = 1
    private var pendingRPC: [String: CheckedContinuation<Data, Error>] = [:]
    private var snapshotBuffers: [UInt32: Data] = [:]
    private var snapshotCallbacks: [UInt32: (String) -> Void] = [:]
    private var outputCallbacks: [UInt32: (String) -> Void] = [:]

    // Local UDS state
    private var udsFD: Int32 = -1
    private var udsReadThread: Thread?
    /// The SSH tunnel an `ssh` host's socket goes through, closed with the connection.
    private var sshTunnel: DeckSSHTunnel?

    // Remote WebSocket state
    private var wsSession: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    /// Why this connection failed, for the calls that find it gone (guarded by `lock`).
    private var connectFailure: HostConnectFailure?
    private var wsReceiveTask: Task<Void, Never>?

    /// `error_data` of a refused request, in the thrown error's `userInfo`.
    static let errorDataKey = "error_data"

    public var onEvent: (@Sendable (String) -> Void)?
    /// `settings.changed`: the area of the server's settings that changed.
    public var onSettingsChange: (@Sendable (String) -> Void)?
    /// A `block.activity_changed` event, before `onEvent` hears its name.
    public var onActivityChange: (@Sendable (DeckActivityChange) -> Void)?
    /// An `agent.quota_changed` event (`agent_quota.v1`), carrying the updated local account quota.
    public var onQuotaChange: (@Sendable (DeckAgentQuotaChangedEvent) -> Void)?
    /// An `app_server.changed` event (`codex_app_server.v1`): a block attached to or detached from
    /// the server's hosted app-server.
    public var onAppServerChange: (@Sendable (_ blockID: String, _ attached: Bool) -> Void)?
    public var onDisconnect: (@Sendable () -> Void)?
    /// `server.stopping`, whatever stops the server: whether it hands its terminals to the next
    /// server (`keep_terminals`, PTY holders), which then runs them with the same ids.
    public var onServerStopping: (@Sendable (_ keepsTerminals: Bool) -> Void)?
    /// `block.holder_restarted`: the PTY holder of a block was restarted. `respawned`: its terminal
    /// started again (a new shell, an agent conversation reopened, the scrollback gone); otherwise
    /// its program was handed to a new holder and nothing it shows changed.
    public var onHolderRestarted: (@Sendable (_ blockID: String, _ respawned: Bool) -> Void)?
    /// After an event that changed what `currentSessions()` lists (or means it must be taken
    /// whole again): a refresh is due. Events that change nothing Deck lists do not call it.
    public var onStateChange: (@Sendable (_ event: String) -> Void)?

    /// The host's last `server.state`, kept up to date from its events (`DeckServerStateMirror`).
    private let mirrorLock = NSLock()
    private var mirror = DeckServerStateMirror()
    /// A `peer.request` from the server (`DeckPeerBridge`): the request id and the op request.
    public var onPeerRequest: (@Sendable (_ id: String, _ request: [String: Any]) -> Void)?

    /// For this Mac's server: the socket to connect to instead of the default one, which is then
    /// not started when nothing answers (a test's scratch or mock server).
    public let localSocketPath: String?

    public init(host: DeckHostConfig, localSocketPath: String? = nil) {
        self.host = host
        self.localSocketPath = localSocketPath
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connected
    }

    public static func defaultLocalStateDir() -> String {
        if let env = ProcessInfo.processInfo.environment["FUGUE_STATE_DIR"], !env.isEmpty {
            return env
        }
        return "/tmp/fugue-\(getuid())"
    }

    /// The arguments for a `fugue-server` Deck starts. In the default runtime directory
    /// (`/tmp/fugue-<uid>`) the server picks its own directories, as when Fugue starts it: sockets
    /// there, settings, token and relay identity in `~/Library/Application Support/Fugue/server`.
    /// A `FUGUE_STATE_DIR` elsewhere is passed as `--state-dir` and holds everything.
    public static func localServerArguments(
        stateDir: String,
        defaultRuntimeDir: String = "/tmp/fugue-\(getuid())"
    ) -> [String] {
        func normalized(_ path: String) -> String {
            URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return normalized(stateDir) == normalized(defaultRuntimeDir) ? [] : ["--state-dir", stateDir]
    }

    public static func defaultLocalSocketPath() -> String {
        // NOTE: Do NOT read `FUGUE_SOCKET` — that env var points to a Fugue GUI window's
        // legacy JSON control socket (`/tmp/fugue-<uid>/<pid>.sock`), not `fugue-server`'s
        // binary framed `server.sock`.
        if let env = ProcessInfo.processInfo.environment["FUGUE_SERVER_SOCKET"], !env.isEmpty {
            return env
        }
        let macDefault = "\(defaultLocalStateDir())/server.sock"
        if FileManager.default.fileExists(atPath: macDefault) {
            return macDefault
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let xdgPath = "\(home)/.local/state/fugue/server.sock"
        if FileManager.default.fileExists(atPath: xdgPath) {
            return xdgPath
        }
        return macDefault
    }

    public func connect() async throws {
        if host.isLocal {
            let sockPath = localSocketPath ?? Self.defaultLocalSocketPath()
            // Not running (no socket, or one a server that quit left): start it, as the terminal would.
            if localSocketPath == nil, !DeckLocalServer.isRunning(socketPath: sockPath) {
                _ = await Task.detached(priority: .userInitiated) { DeckLocalServer.ensureRunning() }.value
            }
            try await connectUDS(path: sockPath)
            // This Mac's server has its menu bar icon (the "Fugue Server" helper), whichever app
            // started it.
            if localSocketPath == nil { DeckLocalServer.ensureMenuBarHelper() }
            return
        }
        switch host.kind {
        case "unixSocket"?:
            try await connectUDS(path: host.url)
            _ = try await rpcRaw(method: "server.version", params: [:])
        case "ssh"?:
            guard let target = DeckSSHTunnel.Target(address: host.url) else {
                throw NSError(domain: "FugueDeck", code: 3, userInfo: [NSLocalizedDescriptionKey: "SSH 地址无效：\(host.url)"])
            }
            let tunnel = try await Task.detached(priority: .userInitiated) { try DeckSSHTunnel.open(target) }.value
            lock.withLock { sshTunnel = tunnel }
            do {
                try await connectUDS(path: tunnel.localSocketPath)
                _ = try await rpcRaw(method: "server.version", params: [:])
            } catch {
                disconnect()
                throw error
            }
        default:
            try await connectRemoteWebSocket()
        }
    }

    // MARK: - Unix Domain Socket

    private func connectUDS(path sockPath: String) async throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "FugueDeck", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 Unix Socket"])
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = sockPath.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            throw NSError(domain: "FugueDeck", code: 2, userInfo: [NSLocalizedDescriptionKey: "Socket 路径过长"])
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() {
                buf[i] = UInt8(bitPattern: b)
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            Darwin.close(fd)
            throw NSError(
                domain: "FugueDeck",
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: host.isLocal
                    ? "未检测到本地 fugue-server (\(sockPath))，请先启动 Fugue 或 fugue-server"
                    : "无法连接 \(sockPath) 上的 fugue-server"]
            )
        }

        lock.withLock {
            udsFD = fd
            connected = true
        }

        let thread = Thread { [weak self] in
            self?.udsReadLoop(fd: fd)
        }
        thread.name = "FugueDeck.UDSReader"
        udsReadThread = thread
        thread.start()
    }

    /// Reads frames until the socket closes. Each frame is handled inside its own autorelease
    /// pool: this thread lives as long as the connection, so its outer pool never drains, and
    /// whatever Foundation autoreleases while a frame is handled (parsed JSON, strings) would stay
    /// for good.
    private func udsReadLoop(fd: Int32) {
        var header = [UInt8](repeating: 0, count: DeckWireFrame.headerLength)
        while true {
            let keepReading = autoreleasepool { () -> Bool in
                guard readExact(fd: fd, into: &header, count: DeckWireFrame.headerLength) else {
                    return false
                }
                let len = header.withUnsafeBytes { ptr in
                    Int(UInt32(littleEndian: ptr.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
                }
                guard len >= 0, len <= DeckWireFrame.maxPayloadLength else { return false }
                var body = [UInt8](repeating: 0, count: len)
                if len > 0 && !readExact(fd: fd, into: &body, count: len) {
                    return false
                }
                if let frame = DeckWireFrame(header: header, payload: Data(body)) {
                    handleIncomingFrame(frame)
                }
                return true
            }
            if !keepReading { break }
        }
        handleDisconnected()
    }

    private func readExact(fd: Int32, into buf: inout [UInt8], count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = buf.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress!.advanced(by: offset), count - offset)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            offset += n
        }
        return true
    }

    // MARK: - Remote WebSocket

    private func connectRemoteWebSocket() async throws {
        guard let norm = normalizeDeckServerURL(host.url, manualToken: host.token) else {
            throw NSError(domain: "FugueDeck", code: 3, userInfo: [NSLocalizedDescriptionKey: "远端地址无效"])
        }
        var wsString = norm.baseURL
            .replacingOccurrences(of: "http://", with: "ws://", options: [.anchored, .caseInsensitive])
            .replacingOccurrences(of: "https://", with: "wss://", options: [.anchored, .caseInsensitive])
        if !wsString.hasSuffix("/v1/ws") {
            wsString += "/v1/ws"
        }
        guard var comps = URLComponents(string: wsString) else {
            throw NSError(domain: "FugueDeck", code: 4, userInfo: [NSLocalizedDescriptionKey: "WebSocket URL 无效"])
        }
        if !norm.token.isEmpty {
            var q = comps.queryItems ?? []
            q.append(URLQueryItem(name: "token", value: norm.token))
            comps.queryItems = q
        }
        guard let url = comps.url else {
            throw NSError(domain: "FugueDeck", code: 5, userInfo: [NSLocalizedDescriptionKey: "无法构建 WebSocket URL"])
        }

        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.connectionProxyDictionary = [:] // Bypass system HTTP proxy for LAN/intranet Devboxes
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        if !norm.token.isEmpty {
            req.setValue("Bearer \(norm.token)", forHTTPHeaderField: "Authorization")
        }
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = DeckWireFrame.maxPayloadLength
        task.resume()

        lock.withLock {
            wsSession = session
            wsTask = task
            connectFailure = nil
            connected = true
        }

        wsReceiveTask = Task { [weak self] in
            await self?.wsReceiveLoop(task: task)
        }

        // Verify live RPC handshake
        _ = try await rpcRaw(method: "server.version", params: [:])
    }

    private func wsReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                if case .data(let data) = message, let frame = DeckWireFrame.decode(data) {
                    autoreleasepool { handleIncomingFrame(frame) }
                }
            } catch {
                // Why it failed, for the calls that wait on it (nil: it was open, and ended).
                if let failure = HostConnectFailure(error, response: task.response) {
                    lock.withLock { if wsTask === task { connectFailure = failure } }
                }
                break
            }
        }
        handleDisconnected()
    }

    // MARK: - Frame Handling & Sending

    private func sendFrame(_ frame: DeckWireFrame) {
        let encoded = frame.encode()
        lock.lock()
        let fd = udsFD
        let task = wsTask
        let ok = connected
        lock.unlock()
        guard ok else { return }

        if fd >= 0 {
            encoded.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                var written = 0
                while written < encoded.count {
                    let n = Darwin.write(fd, base.advanced(by: written), encoded.count - written)
                    if n <= 0 { break }
                    written += n
                }
            }
        } else if let task {
            task.send(.data(encoded)) { _ in }
        }
    }

    private func handleIncomingFrame(_ frame: DeckWireFrame) {
        switch frame.kind {
        case .rpcResponse:
            // The result goes to the caller as the bytes the server sent: no Foundation objects
            // are built for it, and it is not written out again to be parsed once more.
            guard let reply = DeckRPCEnvelope.parse(frame.payload) else { return }
            lock.lock()
            let cont = pendingRPC.removeValue(forKey: reply.id)
            lock.unlock()
            guard let cont else { return }
            if reply.ok {
                cont.resume(returning: reply.resultBody)
            } else {
                let errMsg = reply.error ?? "RPC 失败"
                var info: [String: Any] = [NSLocalizedDescriptionKey: errMsg]
                // The parts of an error Deck words itself (a registered command's).
                let whole = (try? JSONSerialization.jsonObject(with: frame.payload)) as? [String: Any]
                if let data = whole?["error_data"] as? [String: Any] { info[Self.errorDataKey] = data }
                cont.resume(throwing: NSError(domain: "FugueDeckRPC", code: 10, userInfo: info))
            }

        case .event:
            // The envelope is read without parsing its payload, which is handed on as the bytes
            // the server sent; only a peer's request is parsed whole.
            guard let event = DeckServerEventFrame.parse(frame.payload) else { break }
            let name = event.name
            if name == "peer.request" {
                if let json = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                   let id = json["id"] as? String, let request = json["request"] as? [String: Any] {
                    onPeerRequest?(id, request)
                }
                break
            }
            let stateChanged = mirrorLock.withLock { mirror.receive(event) }
            if name == "block.activity_changed",
               let payload = try? JSONSerialization.jsonObject(with: event.payload) as? [String: Any],
               let change = DeckActivityChange.parse(payload: payload) {
                onActivityChange?(change)
            }
            if name == "agent.quota_changed",
               let change = try? JSONDecoder().decode(DeckAgentQuotaChangedEvent.self, from: event.payload) {
                onQuotaChange?(change)
            }
            if name == "settings.changed",
               let payload = try? JSONSerialization.jsonObject(with: event.payload) as? [String: Any],
               let area = payload["area"] as? String {
                onSettingsChange?(area)
            }
            if name == "app_server.changed",
               let payload = try? JSONSerialization.jsonObject(with: event.payload) as? [String: Any],
               let block = (payload["block_id"] as? String) ?? event.blockID,
               let attached = payload["attached"] as? Bool {
                onAppServerChange?(block, attached)
            }
            if name == "server.stopping" || name == "block.holder_restarted" {
                let payload = (try? JSONSerialization.jsonObject(with: event.payload) as? [String: Any]) ?? [:]
                if name == "server.stopping" {
                    onServerStopping?(payload["keep_terminals"] as? Bool == true)
                } else if let block = (payload["block_id"] as? String) ?? event.blockID {
                    onHolderRestarted?(block, payload["done"] as? String == "respawn")
                }
            }
            if stateChanged { onStateChange?(name) }
            onEvent?(name)

        case .snapshotBegin:
            lock.lock()
            snapshotBuffers[frame.streamID] = Data()
            lock.unlock()

        case .snapshotChunk:
            lock.lock()
            snapshotBuffers[frame.streamID, default: Data()].append(frame.payload)
            lock.unlock()

        case .snapshotReady:
            lock.lock()
            let data = snapshotBuffers.removeValue(forKey: frame.streamID)
            let cb = snapshotCallbacks[frame.streamID]
            lock.unlock()
            if let data, let cb {
                cb(String(decoding: data, as: UTF8.self))
            }

        case .ptyOutput:
            lock.lock()
            let cb = outputCallbacks[frame.streamID]
            lock.unlock()
            if let cb {
                let rawBytes = frame.unpackPtyOutput()?.data ?? frame.payload
                cb(String(decoding: rawBytes, as: UTF8.self))
            }

        default:
            break
        }
    }

    private func handleDisconnected() {
        lock.lock()
        let wasConnected = connected
        connected = false
        let waiters = pendingRPC
        pendingRPC.removeAll()
        if udsFD >= 0 {
            Darwin.close(udsFD)
            udsFD = -1
        }
        let tunnel = sshTunnel
        sshTunnel = nil
        let failure = connectFailure
        lock.unlock()
        tunnel?.close()

        let err: any Error = failure ?? NSError(domain: "FugueDeck", code: 99, userInfo: [NSLocalizedDescriptionKey: "连接已断开"])
        for (_, cont) in waiters {
            cont.resume(throwing: err)
        }
        if wasConnected {
            onDisconnect?()
        }
    }

    public func disconnect() {
        lock.lock()
        connected = false
        if udsFD >= 0 {
            Darwin.shutdown(udsFD, SHUT_RDWR)
            Darwin.close(udsFD)
            udsFD = -1
        }
        let task = wsTask
        wsTask = nil
        wsSession?.invalidateAndCancel()
        wsSession = nil
        wsReceiveTask?.cancel()
        wsReceiveTask = nil
        let waiters = pendingRPC
        pendingRPC.removeAll()
        snapshotCallbacks.removeAll()
        outputCallbacks.removeAll()
        let tunnel = sshTunnel
        sshTunnel = nil
        lock.unlock()

        tunnel?.close()
        task?.cancel(with: .normalClosure, reason: nil)
        let err = NSError(domain: "FugueDeck", code: 98, userInfo: [NSLocalizedDescriptionKey: "已主动断开"])
        for (_, cont) in waiters {
            cont.resume(throwing: err)
        }
    }

    // MARK: - High-Level RPC & Streaming API

    /// How long a reply on the listing's path (`server.state`, `webshell.status`) is waited for.
    /// A fugue-server before 2026-12-17 dropped such a reply when its queue to Deck was full (a
    /// burst of events), and the refresh waiting on it then never ended: no later refresh ran,
    /// and the host's tabs stayed as they were (seven new agent tabs went unlisted for over an
    /// hour). A reply that does not come in time fails the call; the next refresh asks again.
    static var listingReplyTimeout: TimeInterval {
        get { listingTimeoutLock.withLock { listingTimeout } }
        set { listingTimeoutLock.withLock { listingTimeout = newValue } }
    }

    private static let listingTimeoutLock = NSLock()
    nonisolated(unsafe) private static var listingTimeout: TimeInterval = 20

    /// - Parameter timeout: fail with `DeckRPCTimeout` when no reply came by then (nil: wait for
    ///   it, or for the connection to end).
    public func rpcRaw(method: String, params: [String: Any] = [:], timeout: TimeInterval? = nil) async throws -> Data {
        guard isConnected else {
            if let failure = lock.withLock({ connectFailure }) { throw failure }
            throw NSError(domain: "FugueDeck", code: 11, userInfo: [NSLocalizedDescriptionKey: "未连接到服务器"])
        }
        let id: String = lock.withLock {
            let v = String(nextRpcID)
            nextRpcID += 1
            return v
        }

        let reqObj: [String: Any] = ["id": id, "method": method, "params": params]
        let body = try JSONSerialization.data(withJSONObject: reqObj)

        let expiry = timeout.map { limit in
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(max(limit, 0) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                let cont = self.lock.withLock { self.pendingRPC.removeValue(forKey: id) }
                cont?.resume(throwing: DeckRPCTimeout(method: method))
            }
        }
        defer { expiry?.cancel() }
        return try await withCheckedThrowingContinuation { cont in
            lock.lock()
            pendingRPC[id] = cont
            lock.unlock()
            sendFrame(DeckWireFrame(kind: .rpcRequest, streamID: 0, payload: body))
        }
    }

    /// Whether the server answers `server.ping` within `timeout` (any answer, an error included,
    /// shows it is there). False also when the connection is down.
    public func answersPing(within timeout: TimeInterval) async -> Bool {
        guard isConnected else { return false }
        let id: String = lock.withLock {
            let v = String(nextRpcID)
            nextRpcID += 1
            return v
        }
        guard let body = try? JSONSerialization.data(withJSONObject: ["id": id, "method": "server.ping", "params": [String: Any]()]) else {
            return false
        }
        let expiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            let cont = self.lock.withLock { self.pendingRPC.removeValue(forKey: id) }
            cont?.resume(throwing: CancellationError())
        }
        defer { expiry.cancel() }
        do {
            _ = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                lock.lock()
                pendingRPC[id] = cont
                lock.unlock()
                sendFrame(DeckWireFrame(kind: .rpcRequest, streamID: 0, payload: body))
            }
            return true
        } catch is CancellationError {
            return false
        } catch let error as NSError where error.domain == "FugueDeck" {
            return false // the connection went down meanwhile
        } catch {
            return true
        }
    }

    /// Ends a connection found dead (it stopped answering pings) as if the server had closed it:
    /// `onDisconnect` runs, and with it whatever reconnects.
    public func abandon() {
        lock.lock()
        let fd = udsFD
        let task = wsTask
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
        task?.cancel(with: .goingAway, reason: nil)
    }

    public func fetchState() async throws -> DeckServerStateSnapshot {
        let data = try await rpcRaw(method: "server.state", timeout: Self.listingReplyTimeout)
        return try JSONDecoder().decode(DeckServerStateSnapshot.self, from: data)
    }

    /// Local-only account quota snapshots for supported agents (`agent.quota`, `agent_quota.v1`).
    public func fetchAgentQuota(agents: [String]? = nil) async throws -> DeckAgentQuotaResponse {
        var params: [String: Any] = [:]
        if let agents { params["agents"] = agents }
        let data = try await rpcRaw(method: "agent.quota", params: params, timeout: 10)
        return try JSONDecoder().decode(DeckAgentQuotaResponse.self, from: data)
    }

    /// How many times `currentSessions()` took the whole `server.state` (tests).
    var fullStateFetches: Int { mirrorLock.withLock { mirror.fullFetches } }

    /// The host's sessions as `server.state` lists them: the state kept from the server's events
    /// when it is current, else a new `server.state` (which is then kept).
    /// - Parameter whole: take a new `server.state` in any case (after Deck changed something
    ///   itself: the reply to its request can come before the server's event about it).
    public func currentSessions(whole: Bool = false) async throws -> [DeckSessionSnapshot] {
        let kept: [DeckSessionSnapshot]? = mirrorLock.withLock {
            if !whole, let current = mirror.current() { return current }
            mirror.beginFetch()
            return nil
        }
        if let kept { return kept }
        do {
            let state = try await fetchState()
            return mirrorLock.withLock { mirror.finishFetch(state.sessions) } ?? state.sessions
        } catch {
            mirrorLock.withLock { _ = mirror.finishFetch(nil) }
            throw error
        }
    }

    /// The server's `features` (`server.version`): empty for a server that lists none (it
    /// predates them), nil when the server could not be asked.
    public func fetchFeatures() async -> [String]? {
        guard let data = try? await rpcRaw(method: "server.version"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (obj["features"] as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// One of the server's activity methods (`block.prompt_sent`, `block.report_activity`, …):
    /// its result object.
    @discardableResult
    public func activityCall(_ method: String, params: [String: Any]) async throws -> [String: Any] {
        let data = try await rpcRaw(method: method, params: params)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    public func fetchTranscript(blockID: String) async throws -> DeckStructuredTranscript {
        let data = try await rpcRaw(method: "block.transcript", params: ["block_id": blockID])
        return try JSONDecoder().decode(DeckStructuredTranscript.self, from: data)
    }

    /// The bytes of an image a prompt in the transcript carried, by its hash (`block.turn_image`).
    public func fetchTurnImage(blockID: String, hash: String) async throws -> Data {
        try DeckTurnImageReply.bytes(from: await rpcRaw(method: "block.turn_image", params: ["block_id": blockID, "hash": hash]))
    }

    public func fetchGitStatus(blockID: String) async throws -> DeckGitStatus {
        let data = try await rpcRaw(method: "block.git_status", params: ["block_id": blockID])
        var git = try JSONDecoder().decode(DeckGitStatus.self, from: data)
        // The names are as git printed them there.
        git.files = git.files.map { DeckGitFileChange(status: $0.status, path: DeckDiffParser.unquotedPath($0.path)) }
        return git
    }

    public func listWorkspaceFiles(blockID: String, relPath: String = "") async throws -> DeckWorkspaceListing {
        let data = try await rpcRaw(
            method: "block.list_files",
            params: ["block_id": blockID, "rel_path": relPath]
        )
        return try JSONDecoder().decode(DeckWorkspaceListing.self, from: data)
    }

    public func readWorkspaceFile(blockID: String, relPath: String) async throws -> DeckFilePreview {
        let data = try await rpcRaw(
            method: "block.read_file",
            params: ["block_id": blockID, "rel_path": relPath]
        )
        return try JSONDecoder().decode(DeckFilePreview.self, from: data)
    }

    /// Tells the server the terminal's reports were shown, so every client counts them as seen.
    public func markBlockSeen(blockID: String) async throws {
        _ = try await rpcRaw(method: "block.mark_seen", params: ["block_id": blockID])
    }

    public func captureBlockPlain(blockID: String) async throws -> String {
        let data = try await rpcRaw(method: "block.capture", params: ["block_id": blockID, "format": "text"])
        guard let reply = try? JSONDecoder().decode(DeckCapturedScreen.self, from: data) else { return "" }
        return reply.output ?? reply.content ?? reply.text ?? ""
    }

    /// Selection changes are posted in order, like subscriptions. No reply is needed.
    func noteWindowView(_ windowID: String?, viewID: UUID) {
        var params = ["view_id": viewID.uuidString]
        params["window_id"] = windowID
        let request: [String: Any] = ["id": "view-" + UUID().uuidString, "method": "window.note_view", "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return }
        sendFrame(DeckWireFrame(kind: .rpcRequest, streamID: 0, payload: data))
    }

    public func subscribeBlock(
        blockID: String,
        onSnapshot: @escaping (String) -> Void,
        onOutput: @escaping (String) -> Void
    ) -> UInt32 {
        lock.lock()
        let sid = nextStreamID
        nextStreamID += 1
        snapshotCallbacks[sid] = onSnapshot
        outputCallbacks[sid] = onOutput
        lock.unlock()

        let body = (try? JSONSerialization.data(withJSONObject: [
            "block_id": blockID,
            "stream_id": sid,
            "format": "vt"
        ])) ?? Data()
        sendFrame(DeckWireFrame(kind: .subscribeBlock, streamID: sid, payload: body))
        return sid
    }

    public func unsubscribeBlock(blockID: String, streamID: UInt32) {
        lock.lock()
        snapshotCallbacks.removeValue(forKey: streamID)
        outputCallbacks.removeValue(forKey: streamID)
        snapshotBuffers.removeValue(forKey: streamID)
        lock.unlock()

        let body = (try? JSONSerialization.data(withJSONObject: [
            "block_id": blockID,
            "stream_id": streamID
        ])) ?? Data()
        sendFrame(DeckWireFrame(kind: .unsubscribeBlock, streamID: streamID, payload: body))
    }

    public func sendPtyInput(streamID: UInt32, text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        sendFrame(DeckWireFrame(kind: .ptyInput, streamID: streamID, payload: data))
    }

    /// Registers this connection as the server's peer `name` (`DeckPeerBridge`).
    public func registerPeer(name: String) async throws {
        _ = try await rpcRaw(method: "peer.register", params: ["name": name])
    }

    /// Answers the server's `peer.request` `id`.
    public func replyToPeerRequest(id: String, result: Result<[String: Any], DeckPeerBridge.Refusal>) async throws {
        var params: [String: Any] = ["id": id]
        switch result {
        case .success(let value):
            params["ok"] = true
            params["result"] = value
        case .failure(let refusal):
            params["ok"] = false
            params["error"] = refusal.message
        }
        _ = try await rpcRaw(method: "peer.reply", params: params)
    }

    public func writeBlock(blockID: String, text: String) async throws {
        _ = try await rpcRaw(method: "block.write", params: ["block_id": blockID, "data": text])
    }
}

/// An RPC whose reply did not come in time (`DeckServerClient.rpcRaw(timeout:)`).
public struct DeckRPCTimeout: LocalizedError, Equatable {
    public let method: String
    public var errorDescription: String? { "\(method) 没有回应" }
}
