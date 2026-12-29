import Darwin
import Foundation
import Network
import os
import Security

enum FeishuWebTerminalRelayState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(publicBaseURL: String)
    case reconnecting(String)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .disconnected: return L("Disconnected")
        case .connecting: return L("Connecting…")
        case .connected: return L("Connected")
        case .reconnecting: return L("Reconnecting…")
        case .failed: return L("Connection failed")
        }
    }
}

/// Maintains an outbound WebSocket reverse tunnel from Fugue to a self-hosted `fugue_relay.py`
/// server and multiplexes incoming browser HTTP + WebSocket streams to the local
/// `FeishuWebTerminalServer` on `127.0.0.1:<localPort>`.
final class FeishuWebTerminalRelayClient: @unchecked Sendable {
    private static let frameOpen: UInt8 = 0x01
    private static let frameData: UInt8 = 0x02
    private static let frameEOF: UInt8 = 0x03
    private static let frameClose: UInt8 = 0x04

    private static let readChunkSize = 32_768
    private static let maxPendingWriteBytes = 2 * 1024 * 1024
    static let maxStreams = 64
    private static let heartbeatInterval: TimeInterval = 25.0
    private static let heartbeatTimeout: TimeInterval = 75.0
    private static let connectTimeout: TimeInterval = 12.0
    private static let muxSendTimeout: TimeInterval = 15.0
    private static let localConnectTimeout: TimeInterval = 5.0
    private static let persistedTunnelIDKey = "fugue.feishu.webTerminalRelay.tunnelID"

    let tunnelID: String
    private let tunnelSecret: String
    private var authTokenValue: String?
    private let localPortProvider: @Sendable () -> UInt16
    var onStateChange: (@Sendable (FeishuWebTerminalRelayState) -> Void)?

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "fugue.feishu.webterm.relay.client", qos: .userInitiated)
    private var generation: UInt64 = 0
    private var targetEndpoint: FeishuWebTerminalRelayEndpoint?
    private var activeSession: TunnelConnection?
    private var reconnectTimer: DispatchSourceTimer?
    private var reconnectAttempt = 0
    private var currentState: FeishuWebTerminalRelayState = .disconnected

    init(
        tunnelID: String? = nil,
        tunnelSecret: String? = nil,
        authToken: String? = nil,
        localPortProvider: @escaping @Sendable () -> UInt16
    ) {
        let cleanedID = tunnelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if FeishuBridgePreferences.isValidRelayTunnelID(cleanedID) {
            self.tunnelID = cleanedID
        } else {
            self.tunnelID = Self.randomHex(bytes: 12)
        }
        let cleanedSecret = tunnelSecret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleanedSecret.count >= 16 && cleanedSecret.count <= 256 {
            self.tunnelSecret = cleanedSecret
        } else {
            self.tunnelSecret = Self.randomHex(bytes: 32)
        }
        let trimmedAuth = authToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.authTokenValue = trimmedAuth.isEmpty ? nil : trimmedAuth
        self.localPortProvider = localPortProvider
    }

    deinit {
        stop()
    }

    var authToken: String? {
        lock.lock()
        defer { lock.unlock() }
        return authTokenValue
    }

    func updateAuthToken(_ token: String?) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lock.lock()
        authTokenValue = trimmed.isEmpty ? nil : trimmed
        lock.unlock()
    }

    /// The identity this app used while it ran the relay tunnel itself, if it ever did: the ID it
    /// saved (or the one typed in Settings) with the secret kept for it. Creates nothing. The
    /// server gets it at the first hand-over, so the relay keeps giving this Mac the address the
    /// user already shared (`FeishuBridgeCoordinator.reconcileRelayWithServerConfig`).
    static func persistedIdentityIfAny(
        defaults: UserDefaults,
        preferredTunnelID: String? = nil
    ) -> (tunnelID: String, tunnelSecret: String)? {
        let candidate = preferredTunnelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let storedID = defaults.string(forKey: persistedTunnelIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let tunnelID = [candidate, storedID].first(where: FeishuBridgePreferences.isValidRelayTunnelID),
              let secret = FeishuCredentialStore.loadRelayTunnelSecret(for: tunnelID, defaults: defaults),
              secret.count >= 16, secret.count <= 256 else { return nil }
        return (tunnelID, secret)
    }

    /// Loads (or generates and persists) a stable `(tunnelID, tunnelSecret)` identity so Web Terminal
    /// card links remain valid across app restarts while keeping the pairing secret in Keychain/vault.
    static func loadOrCreatePersistedIdentity(
        defaults: UserDefaults,
        preferredTunnelID: String? = nil
    ) -> (tunnelID: String, tunnelSecret: String) {
        let candidate = preferredTunnelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let storedID = defaults.string(forKey: persistedTunnelIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedID: String
        if FeishuBridgePreferences.isValidRelayTunnelID(candidate) {
            resolvedID = candidate
        } else if FeishuBridgePreferences.isValidRelayTunnelID(storedID) {
            resolvedID = storedID
        } else {
            resolvedID = randomHex(bytes: 12)
        }
        if storedID != resolvedID {
            defaults.set(resolvedID, forKey: persistedTunnelIDKey)
        }

        if let existingSecret = FeishuCredentialStore.loadRelayTunnelSecret(for: resolvedID, defaults: defaults),
           existingSecret.count >= 16 && existingSecret.count <= 256 {
            return (resolvedID, existingSecret)
        }
        let freshSecret = randomHex(bytes: 32)
        FeishuCredentialStore.saveRelayTunnelSecret(freshSecret, for: resolvedID, defaults: defaults)
        return (resolvedID, freshSecret)
    }

    var state: FeishuWebTerminalRelayState {
        lock.lock()
        defer { lock.unlock() }
        return currentState
    }

    func publicBaseURL(for endpoint: FeishuWebTerminalRelayEndpoint) -> String {
        endpoint.publicBaseURL(tunnelID: tunnelID)
    }

    func start(endpoint: FeishuWebTerminalRelayEndpoint) {
        lock.lock()
        generation &+= 1
        let gen = generation
        targetEndpoint = endpoint
        reconnectAttempt = 0
        let oldSession = activeSession
        activeSession = nil
        let oldTimer = reconnectTimer
        reconnectTimer = nil
        lock.unlock()

        oldTimer?.cancel()
        oldSession?.close()

        queue.async { [weak self] in
            self?.connect(endpoint: endpoint, generation: gen)
        }
    }

    func stop() {
        lock.lock()
        generation &+= 1
        targetEndpoint = nil
        reconnectAttempt = 0
        let oldSession = activeSession
        activeSession = nil
        let oldTimer = reconnectTimer
        reconnectTimer = nil
        lock.unlock()

        oldTimer?.cancel()
        oldSession?.close()
        publishState(.disconnected)
    }

    private func publishState(_ next: FeishuWebTerminalRelayState) {
        lock.lock()
        let changed = (currentState != next)
        currentState = next
        let callback = onStateChange
        lock.unlock()
        if changed {
            callback?(next)
        }
    }

    private func connect(endpoint: FeishuWebTerminalRelayEndpoint, generation gen: UInt64) {
        guard isCurrent(generation: gen) else { return }
        guard let wsURL = endpoint.tunnelWebSocketURL else {
            publishState(.failed(L("Invalid relay server address or port.")))
            return
        }

        lock.lock()
        let attempt = reconnectAttempt
        let currentAuthToken = authTokenValue
        lock.unlock()
        publishState(attempt == 0 ? .connecting : .reconnecting(L(format: "Attempt %d", attempt + 1)))

        let session = TunnelConnection(
            wsURL: wsURL,
            endpoint: endpoint,
            tunnelID: tunnelID,
            tunnelSecret: tunnelSecret,
            authToken: currentAuthToken,
            queue: queue,
            localPortProvider: localPortProvider,
            onRegistered: { [weak self] publicURL in
                guard let self, self.isCurrent(generation: gen) else { return }
                self.lock.lock()
                self.reconnectAttempt = 0
                self.lock.unlock()
                self.publishState(.connected(publicBaseURL: publicURL))
            },
            onDisconnected: { [weak self] reason in
                self?.handleDisconnect(endpoint: endpoint, generation: gen, reason: reason)
            }
        )

        lock.lock()
        guard self.generation == gen else {
            lock.unlock()
            session.close()
            return
        }
        activeSession = session
        lock.unlock()

        session.start()
    }

    /// Exponential reconnect backoff capped at 30s (`min(attempt - 1, 5)` -> 1, 2, 4, 8, 16, 30s)
    /// with ±20% jitter so disconnected clients do not stampede the relay on recovery.
    static func reconnectBackoffDelay(
        attempt: Int,
        jitterUnit: Double = Double.random(in: 0.0...1.0)
    ) -> TimeInterval {
        let clampedAttempt = max(1, attempt)
        let base = min(30.0, pow(2.0, Double(min(clampedAttempt - 1, 5))))
        let unit = min(1.0, max(0.0, jitterUnit))
        let jitterFactor = 0.8 + (0.4 * unit)
        return base * jitterFactor
    }

    private func handleDisconnect(
        endpoint: FeishuWebTerminalRelayEndpoint,
        generation gen: UInt64,
        reason: String
    ) {
        lock.lock()
        guard self.generation == gen else {
            lock.unlock()
            return
        }
        activeSession = nil
        reconnectAttempt += 1
        let attempt = reconnectAttempt
        let delay = Self.reconnectBackoffDelay(attempt: attempt)
        let oldTimer = reconnectTimer
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            self?.connect(endpoint: endpoint, generation: gen)
        }
        reconnectTimer = timer
        lock.unlock()

        oldTimer?.cancel()
        publishState(attempt <= 1 ? .failed(reason) : .reconnecting(reason))
        timer.resume()
    }

    private func isCurrent(generation gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.generation == gen
    }

    /// What Settings shows when the relay refuses the tunnel because of its auth token.
    static func unauthorizedReason(hasAuthToken: Bool) -> String {
        hasAuthToken
            ? L("The relay rejected the auth token. Paste the token its deploy script printed into Relay auth token.")
            : L("This relay requires an auth token. Paste the token its deploy script printed into Relay auth token.")
    }

    private static func randomHex(bytes count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
            .prefix(count * 2)
            .description
    }

    // MARK: - Active Tunnel WebSocket Session

    private final class TunnelConnection: @unchecked Sendable {
        private let wsURL: URL
        private let endpoint: FeishuWebTerminalRelayEndpoint
        private let tunnelID: String
        private let tunnelSecret: String
        private let hasAuthToken: Bool
        private let queue: DispatchQueue
        private let localPortProvider: @Sendable () -> UInt16
        private let onRegistered: @Sendable (String) -> Void
        private let onDisconnected: @Sendable (String) -> Void

        private let lock = NSLock()
        private let connection: NWConnection
        /// All mutations and reads of `streams` happen on `queue` (except snapshot teardown dispatched to `queue`).
        private var streams: [UInt32: LocalStreamBridge] = [:]
        private var closed = false
        private var registered = false
        private var lastActivity = Date()
        private var connectTimer: DispatchSourceTimer?
        private var heartbeatTimer: DispatchSourceTimer?

        init(
            wsURL: URL,
            endpoint: FeishuWebTerminalRelayEndpoint,
            tunnelID: String,
            tunnelSecret: String,
            authToken: String?,
            queue: DispatchQueue,
            localPortProvider: @escaping @Sendable () -> UInt16,
            onRegistered: @escaping @Sendable (String) -> Void,
            onDisconnected: @escaping @Sendable (String) -> Void
        ) {
            self.wsURL = wsURL
            self.endpoint = endpoint
            self.tunnelID = tunnelID
            self.tunnelSecret = tunnelSecret
            self.hasAuthToken = !(authToken ?? "").isEmpty
            self.queue = queue
            self.localPortProvider = localPortProvider
            self.onRegistered = onRegistered
            self.onDisconnected = onDisconnected

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.connectionTimeout = Int(FeishuWebTerminalRelayClient.connectTimeout)

            let parameters: NWParameters
            if wsURL.scheme?.lowercased() == "wss" {
                parameters = NWParameters(tls: NWProtocolTLS.Options(), tcp: tcpOptions)
            } else {
                parameters = NWParameters(tls: nil, tcp: tcpOptions)
            }
            let wsOptions = NWProtocolWebSocket.Options()
            wsOptions.autoReplyPing = true
            wsOptions.maximumMessageSize = 1_048_576
            if let authToken, !authToken.isEmpty {
                wsOptions.setAdditionalHeaders([("Authorization", "Bearer \(authToken)")])
            }
            parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

            self.connection = NWConnection(to: .url(wsURL), using: parameters)
        }

        func start() {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + FeishuWebTerminalRelayClient.connectTimeout)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let isDone = self.registered || self.closed
                self.lock.unlock()
                if !isDone {
                    self.failAndClose("Connection timed out")
                }
            }
            lock.lock()
            connectTimer = timer
            lock.unlock()
            timer.resume()

            connection.stateUpdateHandler = { [weak self] state in
                self?.handleConnectionState(state)
            }
            connection.start(queue: queue)
        }

        func close() {
            let (cTimer, hTimer) = markClosedTimers()
            cTimer?.cancel()
            hTimer?.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            // Strongly capture `self` so every active LocalStreamBridge runs `close()` on `queue`
            // (resuming and cancelling any suspended DispatchSource) before TunnelConnection deinits.
            queue.async {
                let all = Array(self.streams.values)
                self.streams.removeAll()
                for stream in all {
                    stream.close()
                }
            }
        }

        private func failAndClose(_ reason: String) {
            let (cTimer, hTimer, shouldNotify) = markClosedTimersWithNotificationFlag()
            cTimer?.cancel()
            hTimer?.cancel()
            connection.stateUpdateHandler = nil
            connection.cancel()
            // Always called on `queue`, so close all local streams immediately without blocking.
            let all = Array(streams.values)
            streams.removeAll()
            for stream in all {
                stream.close()
            }
            if shouldNotify {
                onDisconnected(reason)
            }
        }

        private func markClosedTimers() -> (DispatchSourceTimer?, DispatchSourceTimer?) {
            lock.lock()
            defer { lock.unlock() }
            closed = true
            let ct = connectTimer
            let ht = heartbeatTimer
            connectTimer = nil
            heartbeatTimer = nil
            return (ct, ht)
        }

        private func markClosedTimersWithNotificationFlag() -> (DispatchSourceTimer?, DispatchSourceTimer?, Bool) {
            lock.lock()
            defer { lock.unlock() }
            if closed {
                return (nil, nil, false)
            }
            closed = true
            let ct = connectTimer
            let ht = heartbeatTimer
            connectTimer = nil
            heartbeatTimer = nil
            return (ct, ht, true)
        }

        private func handleConnectionState(_ state: NWConnection.State) {
            switch state {
            case .ready:
                sendRegistrationFrame()
                receiveNextMessage()
            case .waiting(let error):
                failAndClose(error.localizedDescription)
            case .failed(let error):
                failAndClose(error.localizedDescription)
            case .cancelled:
                failAndClose("Disconnected")
            default:
                break
            }
        }

        private func sendRegistrationFrame() {
            let payload: [String: Any] = [
                "type": "register",
                "version": 1,
                "tunnelId": tunnelID,
                "secret": tunnelSecret
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
                failAndClose("Failed to encode registration")
                return
            }
            sendWebSocketMessage(opcode: .text, data: data) { [weak self] error in
                if let error {
                    self?.failAndClose(error.localizedDescription)
                }
            }
        }

        private func startHeartbeat() {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(
                deadline: .now() + FeishuWebTerminalRelayClient.heartbeatInterval,
                repeating: FeishuWebTerminalRelayClient.heartbeatInterval
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let isClosed = self.closed
                let idle = Date().timeIntervalSince(self.lastActivity)
                self.lock.unlock()
                if isClosed { return }
                if idle > FeishuWebTerminalRelayClient.heartbeatTimeout {
                    self.failAndClose("Relay heartbeat timed out")
                    return
                }
                self.sendWebSocketMessage(opcode: .text, data: Data(#"{"type":"ping"}"#.utf8)) { [weak self] error in
                    if let error {
                        self?.failAndClose(error.localizedDescription)
                    }
                }
            }
            lock.lock()
            if closed {
                lock.unlock()
                timer.cancel()
                timer.resume()
                return
            }
            heartbeatTimer?.cancel()
            heartbeatTimer = timer
            lock.unlock()
            timer.resume()
        }

        private func receiveNextMessage() {
            connection.receiveMessage { [weak self] content, context, _, error in
                guard let self else { return }
                if let error {
                    self.failAndClose(error.localizedDescription)
                    return
                }

                self.lock.lock()
                let isClosed = self.closed
                self.lastActivity = Date()
                self.lock.unlock()
                if isClosed { return }

                let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                let opcode = wsMeta?.opcode ?? .binary

                switch opcode {
                case .text:
                    if let content {
                        self.handleTextControlMessage(content)
                    }
                case .binary:
                    if let content {
                        self.handleBinaryMuxFrame(content)
                    }
                case .close:
                    self.failAndClose("Relay closed the tunnel")
                    return
                default:
                    break
                }

                self.receiveNextMessage()
            }
        }

        private func handleTextControlMessage(_ data: Data) {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["type"] as? String else {
                return
            }
            switch type {
            case "registered":
                lock.lock()
                let shouldActivate = !closed && !registered
                registered = true
                let ct = connectTimer
                connectTimer = nil
                lock.unlock()
                ct?.cancel()
                if shouldActivate {
                    startHeartbeat()
                    onRegistered(endpoint.publicBaseURL(tunnelID: tunnelID))
                }
            case "ping":
                sendWebSocketMessage(opcode: .text, data: Data(#"{"type":"pong"}"#.utf8), completion: nil)
            case "pong":
                break
            case "error":
                if (json["code"] as? String) == "unauthorized" {
                    failAndClose(FeishuWebTerminalRelayClient.unauthorizedReason(hasAuthToken: hasAuthToken))
                    return
                }
                let message = (json["message"] as? String) ?? "Relay rejected tunnel"
                failAndClose(message)
            default:
                break
            }
        }

        private func handleBinaryMuxFrame(_ data: Data) {
            guard data.count >= 5 else { return }
            let frameType = data[data.startIndex]
            let b1 = UInt32(data[data.startIndex + 1]) << 24
            let b2 = UInt32(data[data.startIndex + 2]) << 16
            let b3 = UInt32(data[data.startIndex + 3]) << 8
            let b4 = UInt32(data[data.startIndex + 4])
            let streamID = b1 | b2 | b3 | b4
            let payload = data.count > 5 ? Data(data[(data.startIndex + 5)...]) : Data()

            switch frameType {
            case FeishuWebTerminalRelayClient.frameOpen:
                let localPort = localPortProvider()
                guard localPort != 0 else {
                    sendMuxFrame(type: FeishuWebTerminalRelayClient.frameClose, streamID: streamID, payload: Data(), completion: nil)
                    return
                }
                lock.lock()
                let isClosed = closed
                lock.unlock()
                if isClosed { return }
                if streams[streamID] == nil && streams.count >= FeishuWebTerminalRelayClient.maxStreams {
                    sendMuxFrame(type: FeishuWebTerminalRelayClient.frameClose, streamID: streamID, payload: Data(), completion: nil)
                    return
                }
                let bridge = LocalStreamBridge(
                    streamID: streamID,
                    localPort: localPort,
                    queue: queue,
                    sendMux: { [weak self] type, id, chunk, completion in
                        guard let self else {
                            completion?(false)
                            return
                        }
                        self.sendMuxFrame(type: type, streamID: id, payload: chunk) { error in
                            completion?(error == nil)
                        }
                    },
                    onFinished: { [weak self] id, finishedBridge in
                        self?.removeStream(id, expected: finishedBridge)
                    }
                )
                let existing = streams.updateValue(bridge, forKey: streamID)
                existing?.close()
                bridge.start()
                if !payload.isEmpty {
                    bridge.enqueueWrite(payload)
                }

            case FeishuWebTerminalRelayClient.frameData:
                streams[streamID]?.enqueueWrite(payload)

            case FeishuWebTerminalRelayClient.frameEOF:
                streams[streamID]?.enqueueEOF()

            case FeishuWebTerminalRelayClient.frameClose:
                if let bridge = streams.removeValue(forKey: streamID) {
                    bridge.close()
                }

            default:
                break
            }
        }

        private func removeStream(_ streamID: UInt32, expected: LocalStreamBridge) {
            if streams[streamID] === expected {
                streams.removeValue(forKey: streamID)
            }
        }

        private func sendWebSocketMessage(
            opcode: NWProtocolWebSocket.Opcode,
            data: Data,
            completion: (@Sendable (NWError?) -> Void)?
        ) {
            let meta = NWProtocolWebSocket.Metadata(opcode: opcode)
            let ctx = NWConnection.ContentContext(identifier: "fugue-relay", metadata: [meta])
            connection.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { error in
                completion?(error)
            })
        }

        private func encodeMuxFrame(type: UInt8, streamID: UInt32, payload: Data) -> Data {
            var frame = Data(capacity: 5 + payload.count)
            frame.append(type)
            var beID = streamID.bigEndian
            withUnsafeBytes(of: &beID) { frame.append(contentsOf: $0) }
            if !payload.isEmpty {
                frame.append(payload)
            }
            return frame
        }

        /// Sends one multiplexed binary frame asynchronously on `Network.framework` without blocking
        /// any GCD thread; callers receive `.contentProcessed` backpressure via `completion`.
        private func sendMuxFrame(
            type: UInt8,
            streamID: UInt32,
            payload: Data,
            completion: (@Sendable (NWError?) -> Void)?
        ) {
            lock.lock()
            let isClosed = closed
            lock.unlock()
            if isClosed {
                completion?(.posix(.ECANCELED))
                return
            }
            let frame = encodeMuxFrame(type: type, streamID: streamID, payload: payload)
            sendWebSocketMessage(opcode: .binary, data: frame, completion: completion)
        }
    }

    // MARK: - Non-Blocking Loopback TCP Stream Bridge (all I/O driven by DispatchSource on `queue`)

    private final class LocalStreamBridge: @unchecked Sendable {
        private let streamID: UInt32
        private let localPort: UInt16
        private let queue: DispatchQueue
        private let sendMux: @Sendable (UInt8, UInt32, Data, (@Sendable (Bool) -> Void)?) -> Void
        private let onFinished: @Sendable (UInt32, LocalStreamBridge) -> Void

        private var fd: Int32 = -1
        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        private var readSuspended = false
        private var writeSuspended = false
        private var fdOwnedBySources = false
        private var connectTimer: DispatchSourceTimer?
        private var sendWatchdogTimer: DispatchSourceTimer?

        private var connecting = false
        private var closed = false
        private var sentEOF = false
        private var pendingEOF = false
        private var muxInFlight = false
        private var outboundChunks: [Data] = []
        private var outboundHeadOffset = 0
        private var pendingWriteBytes = 0
        private var readBuffer = [UInt8](repeating: 0, count: FeishuWebTerminalRelayClient.readChunkSize)

        init(
            streamID: UInt32,
            localPort: UInt16,
            queue: DispatchQueue,
            sendMux: @escaping @Sendable (UInt8, UInt32, Data, (@Sendable (Bool) -> Void)?) -> Void,
            onFinished: @escaping @Sendable (UInt32, LocalStreamBridge) -> Void
        ) {
            self.streamID = streamID
            self.localPort = localPort
            self.queue = queue
            self.sendMux = sendMux
            self.onFinished = onFinished
        }

        deinit {
            let sock = fd
            fd = -1
            if let rs = readSource {
                rs.setEventHandler(handler: nil)
                if readSuspended {
                    readSuspended = false
                    rs.resume()
                }
                rs.cancel()
                readSource = nil
            }
            if let ws = writeSource {
                ws.setEventHandler(handler: nil)
                if writeSuspended {
                    writeSuspended = false
                    ws.resume()
                }
                ws.cancel()
                writeSource = nil
            }
            if !fdOwnedBySources && sock >= 0 {
                Darwin.close(sock)
            }
        }

        func start() {
            guard !closed else { return }

            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else {
                sendMux(FeishuWebTerminalRelayClient.frameClose, streamID, Data(), nil)
                closed = true
                onFinished(streamID, self)
                return
            }
            _ = fcntl(sock, F_SETFD, FD_CLOEXEC)
            let flags = fcntl(sock, F_GETFL)
            if flags >= 0 {
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            }
            var one: Int32 = 1
            setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = localPort.bigEndian
            inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            let connectErr = rc < 0 ? errno : 0
            guard rc == 0 || connectErr == EINPROGRESS else {
                Darwin.close(sock)
                sendMux(FeishuWebTerminalRelayClient.frameClose, streamID, Data(), nil)
                closed = true
                onFinished(streamID, self)
                return
            }

            fd = sock
            connecting = (rc != 0)
            setupSources(sock)

            if connecting {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + FeishuWebTerminalRelayClient.localConnectTimeout)
                timer.setEventHandler { [weak self] in
                    guard let self, self.connecting, !self.closed else { return }
                    self.terminateWithCloseFrame()
                }
                connectTimer = timer
                timer.resume()
                resumeWriteSource()
            } else {
                resumeReadSource()
                flushOutbound()
            }
        }

        private func setupSources(_ sock: Int32) {
            fdOwnedBySources = true

            // Transfer `sock` ownership to a standalone refcounted closer independent of `self`
            // so `Darwin.close(sock)` always runs after both kqueue sources cancel, even if this
            // bridge deinits before the asynchronous cancel handlers execute on `queue`.
            let cancelCounter = OSAllocatedUnfairLock(initialState: 2)
            let releaseFDOnCancel: @Sendable () -> Void = {
                let left = cancelCounter.withLock { c -> Int in
                    c -= 1
                    return c
                }
                if left == 0 && sock >= 0 {
                    Darwin.close(sock)
                }
            }

            let rs = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
            rs.setEventHandler { [weak self] in
                self?.handleReadable()
            }
            rs.setCancelHandler(handler: releaseFDOnCancel)
            readSource = rs
            readSuspended = true

            let ws = DispatchSource.makeWriteSource(fileDescriptor: sock, queue: queue)
            ws.setEventHandler { [weak self] in
                self?.handleWritable()
            }
            ws.setCancelHandler(handler: releaseFDOnCancel)
            writeSource = ws
            writeSuspended = true
        }

        private func suspendReadSource() {
            guard let rs = readSource, !readSuspended else { return }
            rs.suspend()
            readSuspended = true
        }

        private func resumeReadSource() {
            guard let rs = readSource, readSuspended, !closed else { return }
            readSuspended = false
            rs.resume()
        }

        private func suspendWriteSource() {
            guard let ws = writeSource, !writeSuspended else { return }
            ws.suspend()
            writeSuspended = true
        }

        private func resumeWriteSource() {
            guard let ws = writeSource, writeSuspended, !closed else { return }
            writeSuspended = false
            ws.resume()
        }

        private func handleWritable() {
            guard !closed, fd >= 0 else { return }
            if connecting {
                connectTimer?.cancel()
                connectTimer = nil
                var soErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) != 0 || soErr != 0 {
                    terminateWithCloseFrame()
                    return
                }
                connecting = false
                if !muxInFlight {
                    resumeReadSource()
                }
            }
            flushOutbound()
        }

        private func handleReadable() {
            guard !closed, !connecting, !muxInFlight, fd >= 0 else { return }

            let n = Darwin.read(fd, &readBuffer, readBuffer.count)
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                terminateWithCloseFrame()
                return
            }

            if n == 0 {
                sentEOF = true
                suspendReadSource()
                sendMux(FeishuWebTerminalRelayClient.frameEOF, streamID, Data()) { [weak self] _ in
                    guard let self else { return }
                    self.close()
                    self.onFinished(self.streamID, self)
                }
                return
            }

            // Suspend further local reads until Network.framework finishes accepting this mux frame,
            // providing non-blocking backpressure and strict frame ordering without any semaphore.
            let chunk = Data(readBuffer.prefix(n))
            muxInFlight = true
            suspendReadSource()

            let watchdog = DispatchSource.makeTimerSource(queue: queue)
            watchdog.schedule(deadline: .now() + FeishuWebTerminalRelayClient.muxSendTimeout)
            watchdog.setEventHandler { [weak self] in
                guard let self, self.muxInFlight, !self.closed else { return }
                self.terminateWithCloseFrame()
            }
            sendWatchdogTimer?.cancel()
            sendWatchdogTimer = watchdog
            watchdog.resume()

            sendMux(FeishuWebTerminalRelayClient.frameData, streamID, chunk) { [weak self] ok in
                guard let self else { return }
                self.sendWatchdogTimer?.cancel()
                self.sendWatchdogTimer = nil
                self.muxInFlight = false
                guard ok, !self.closed else {
                    if !self.closed {
                        self.terminateWithCloseFrame()
                    }
                    return
                }
                self.resumeReadSource()
            }
        }

        func enqueueWrite(_ data: Data) {
            guard !data.isEmpty, !closed else { return }
            if pendingWriteBytes + data.count > FeishuWebTerminalRelayClient.maxPendingWriteBytes {
                terminateWithCloseFrame()
                return
            }
            outboundChunks.append(data)
            pendingWriteBytes += data.count
            if !connecting {
                flushOutbound()
            }
        }

        func enqueueEOF() {
            guard !closed else { return }
            pendingEOF = true
            if !connecting && outboundChunks.isEmpty && fd >= 0 {
                _ = Darwin.shutdown(fd, SHUT_WR)
            }
        }

        private func flushOutbound() {
            guard !closed, !connecting, fd >= 0 else { return }
            while !outboundChunks.isEmpty {
                let head = outboundChunks[0]
                let remaining = head.count - outboundHeadOffset
                guard remaining > 0 else {
                    outboundChunks.removeFirst()
                    outboundHeadOffset = 0
                    continue
                }
                let result: (Int, Int32) = head.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return (remaining, 0) }
                    let w = Darwin.write(fd, base.advanced(by: outboundHeadOffset), remaining)
                    return (w, w < 0 ? errno : 0)
                }
                let (written, err) = result
                if written < 0 {
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        resumeWriteSource()
                        return
                    }
                    terminateWithCloseFrame()
                    return
                }
                if written == 0 {
                    terminateWithCloseFrame()
                    return
                }
                outboundHeadOffset += written
                pendingWriteBytes = max(0, pendingWriteBytes - written)
                if outboundHeadOffset >= head.count {
                    outboundChunks.removeFirst()
                    outboundHeadOffset = 0
                }
            }
            suspendWriteSource()
            if pendingEOF {
                pendingEOF = false
                _ = Darwin.shutdown(fd, SHUT_WR)
            }
        }

        private func terminateWithCloseFrame() {
            let shouldSendClose = !closed && !sentEOF
            close()
            if shouldSendClose {
                sendMux(FeishuWebTerminalRelayClient.frameClose, streamID, Data(), nil)
            }
            onFinished(streamID, self)
        }

        func close() {
            guard !closed else { return }
            closed = true
            connectTimer?.cancel()
            connectTimer = nil
            sendWatchdogTimer?.cancel()
            sendWatchdogTimer = nil
            outboundChunks.removeAll(keepingCapacity: false)
            outboundHeadOffset = 0
            pendingWriteBytes = 0

            let currentFD = fd
            fd = -1
            if currentFD >= 0 {
                _ = Darwin.shutdown(currentFD, SHUT_RDWR)
            }
            if let rs = readSource {
                if readSuspended {
                    readSuspended = false
                    rs.resume()
                }
                rs.cancel()
                readSource = nil
            }
            if let ws = writeSource {
                if writeSuspended {
                    writeSuspended = false
                    ws.resume()
                }
                ws.cancel()
                writeSource = nil
            }
            if !fdOwnedBySources && currentFD >= 0 {
                Darwin.close(currentFD)
            }
        }
    }
}
