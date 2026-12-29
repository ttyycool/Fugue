import AppKit
import Combine
import Foundation
import FugueControlProtocol
import FugueRPCWire
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Remote Host Address & Record

enum RemoteHostAddressKind: String, Codable, Equatable, Sendable {
    case ssh
    case http
    case https
    case unixSocket

    var badgeLabel: String {
        switch self {
        case .ssh: return "SSH"
        case .http: return "HTTP"
        case .https: return "HTTPS"
        case .unixSocket: return "Socket"
        }
    }

    var symbol: String {
        switch self {
        case .ssh: return "lock.shield"
        case .http: return "network"
        case .https: return "lock.fill"
        case .unixSocket: return "point.3.connected.trianglepath.dotted"
        }
    }
}

struct ParsedRemoteHostAddress: Equatable, Sendable {
    let kind: RemoteHostAddressKind
    let normalizedAddress: String
    let displayHost: String
    let sshTarget: String?
    let sshPort: Int?
    let wsURL: URL?
    let socketPath: String?
    let extractedToken: String?
    let relayTunnelID: String?

    var isRelayed: Bool { relayTunnelID != nil }

    /// Extracts `/t/<tunnelId>` (or `/prefix/t/<tunnelId>`) from a relay URL path,
    /// ignoring trailing `/mobile`, `/v1/ws`, `/healthz`, etc.
    static func extractRelayPathPrefix(from path: String) -> (prefix: String, tunnelID: String)? {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let tIndex = segments.firstIndex(of: "t"), tIndex + 1 < segments.count else {
            return nil
        }
        let tunnelID = segments[tIndex + 1]
        guard tunnelID.count >= 8,
              tunnelID.count <= 64,
              tunnelID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        let prefix = "/" + segments[0...(tIndex + 1)].joined(separator: "/")
        return (prefix, tunnelID)
    }

    /// Parses HTTP, HTTPS, WS, WSS, Relay (`/t/<tunnelId>`), SSH, bare `host:port`, or absolute Unix socket addresses:
    /// - `ssh://user@192.0.2.22` / `ssh://user@host:2222`
    /// - `user@192.0.2.22` (shorthand for `ssh://`)
    /// - `http://192.0.2.22:17777` / `https://box.example.com`
    /// - `http://192.0.2.22:17777/mobile?token=abc` (auto-extracts token & normalizes)
    /// - `http://192.0.2.22:8765/t/win-12345678/mobile?token=abc` (preserves `/t/<tunnelId>` relay route)
    /// - `192.0.2.22:17777` (bare hostname and port)
    /// - `/tmp/fugue-501/server.sock` (absolute Unix socket path)
    static func parse(_ rawInput: String) -> Result<ParsedRemoteHostAddress, RemoteHostParseError> {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.empty)
        }
        guard !trimmed.contains(where: { $0.isWhitespace }) else {
            return .failure(.containsWhitespace)
        }

        // Absolute Unix socket path (`/path/to/server.sock` or `~/...`)
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            guard expanded.count > 1 else {
                return .failure(.invalidSocket)
            }
            let url = URL(fileURLWithPath: expanded)
            let last = url.lastPathComponent
            let parent = url.deletingLastPathComponent().lastPathComponent
            let label = (last == "server.sock" && !parent.isEmpty && parent != "/") ? parent : last
            return .success(ParsedRemoteHostAddress(
                kind: .unixSocket,
                normalizedAddress: expanded,
                displayHost: label,
                sshTarget: nil,
                sshPort: nil,
                wsURL: nil,
                socketPath: expanded,
                extractedToken: nil,
                relayTunnelID: nil
            ))
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("ws://") || lower.hasPrefix("wss://") {
            guard var comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty else {
                return .failure(.invalidURL)
            }
            let isSecure = lower.hasPrefix("https://") || lower.hasPrefix("wss://")
            let extractedToken = comps.queryItems?.first(where: { $0.name == "token" })?.value
            let portSuffix = comps.port.map { ":\($0)" } ?? ""
            let normalizedScheme = isSecure ? "https" : "http"
            let relayInfo = extractRelayPathPrefix(from: comps.path)
            let basePath = relayInfo?.prefix ?? ""
            let normalized = "\(normalizedScheme)://\(host)\(portSuffix)\(basePath)"

            comps.scheme = isSecure ? "wss" : "ws"
            comps.path = "\(basePath)/v1/ws"
            comps.queryItems = nil
            comps.fragment = nil
            guard let wsURL = comps.url else {
                return .failure(.invalidURL)
            }
            return .success(ParsedRemoteHostAddress(
                kind: isSecure ? .https : .http,
                normalizedAddress: normalized,
                displayHost: relayInfo?.tunnelID ?? (host + portSuffix),
                sshTarget: nil,
                sshPort: nil,
                wsURL: wsURL,
                socketPath: nil,
                extractedToken: extractedToken,
                relayTunnelID: relayInfo?.tunnelID
            ))
        }

        // Explicit `ssh://user@host[:port]` or shorthand `user@host[:port]`
        if lower.hasPrefix("ssh://") || trimmed.contains("@") {
            let sshString = lower.hasPrefix("ssh://") ? trimmed : "ssh://\(trimmed)"
            guard let comps = URLComponents(string: sshString), let host = comps.host, !host.isEmpty else {
                return .failure(.invalidSSH)
            }
            let target: String
            if let user = comps.user, !user.isEmpty {
                target = "\(user)@\(host)"
            } else {
                target = host
            }
            let port = comps.port
            let normalized = "ssh://\(target)" + (port.map { ":\($0)" } ?? "")
            return .success(ParsedRemoteHostAddress(
                kind: .ssh,
                normalizedAddress: normalized,
                displayHost: host,
                sshTarget: target,
                sshPort: port,
                wsURL: nil,
                socketPath: nil,
                extractedToken: nil,
                relayTunnelID: nil
            ))
        }

        // Bare `hostname:port` (Baseline: "Enter an HTTP or HTTPS URL, an ssh:// address, a bare hostname and port, or an absolute socket path.")
        if let colon = trimmed.lastIndex(of: ":"),
           !trimmed.contains("://"),
           let port = Int(trimmed[trimmed.index(after: colon)...]),
           port > 0 && port <= 65535 {
            let hostPart = String(trimmed[..<colon])
            if !hostPart.isEmpty,
               var comps = URLComponents(string: "http://\(trimmed)"),
               let host = comps.host, !host.isEmpty {
                let normalized = "http://\(host):\(port)"
                comps.scheme = "ws"
                comps.path = "/v1/ws"
                comps.queryItems = nil
                comps.fragment = nil
                if let wsURL = comps.url {
                    return .success(ParsedRemoteHostAddress(
                        kind: .http,
                        normalizedAddress: normalized,
                        displayHost: "\(host):\(port)",
                        sshTarget: nil,
                        sshPort: nil,
                        wsURL: wsURL,
                        socketPath: nil,
                        extractedToken: nil,
                        relayTunnelID: nil
                    ))
                }
            }
        }

        return .failure(.invalidAddress(trimmed))
    }
}

enum RemoteHostParseError: LocalizedError, Equatable {
    case empty
    case emptyHostName
    case duplicateHost
    case hostNotFound
    case containsWhitespace
    case invalidURL
    case invalidSSH
    case invalidSocket
    case notASocket(String)
    case invalidAddress(String)

    var errorDescription: String? {
        switch self {
        case .empty: return L("Enter a server’s address, an ssh:// login, or a socket path.")
        case .emptyHostName: return L("Enter a host name.")
        case .duplicateHost: return L("That remote host is already saved.")
        case .hostNotFound: return L("The remote host couldn't be updated.")
        case .containsWhitespace: return L("Host address cannot contain spaces.")
        case .invalidURL: return L("Enter an HTTP or HTTPS URL, an ssh:// address, a bare hostname and port, or an absolute socket path.")
        case .invalidSSH: return L("Enter a valid SSH address, such as ssh://user@host.")
        case .invalidSocket: return L("Enter an absolute Unix socket path, such as /tmp/fugue/server.sock.")
        case .notASocket(let path): return L(format: "“%@” is not a socket", path)
        case .invalidAddress(let raw):
            return L(format: "“%@” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path", raw)
        }
    }
}

struct RemoteHostRecord: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var label: String
    var address: String
    var kind: RemoteHostAddressKind
    var token: String?

    var displayName: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if case .success(let parsed) = ParsedRemoteHostAddress.parse(address) {
            return parsed.displayHost
        }
        return address
    }
}

enum RemoteHostConnectionState: Equatable, Sendable {
    case connecting
    case connected(ServerInfoDTO)
    case reconnecting(attempt: Int, reason: String?)
    case disconnected(String?)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    /// A try is under way or due soon ("Connecting…", "Reconnecting (n)").
    var isTrying: Bool {
        switch self {
        case .connecting, .reconnecting: return true
        case .connected, .disconnected: return false
        }
    }

    var statusText: String {
        switch self {
        case .connecting:
            return L("Connecting…")
        case .connected(let info):
            return "\(L("Connected")) · v\(info.version) · \(info.session_count) \(L("sessions"))"
        case .reconnecting(let attempt, _):
            return "\(L("Reconnecting")) (\(attempt))…"
        case .disconnected(let reason):
            if let reason, !reason.isEmpty { return reason }
            return L("Disconnected")
        }
    }
}

// MARK: - Remote Host Manager

/// The saved remote hosts and the Terminal's connections to them.
///
/// This Mac's `fugue-server` keeps the list (`remote_hosts.v1`, shared with Fugue Agents and the
/// `fugue --host` CLI): once attached (`attachRegistry`), the manager loads, adds, edits and
/// removes hosts through it and follows `remote_hosts.changed`, keeping a copy in its defaults.
/// Its first attach hands the server the hosts saved here before (`remote_hosts.import`, once).
/// Without such a server (Debug builds running local PTYs, an older server) the list stays in
/// the defaults only. Connections stay here: each client connects to a host itself.
///
/// A host that fails or drops keeps being tried (`FugueReconnectPolicy`: 2, 4, 8, 16, 30 s, then
/// every minute, with jitter) until it answers, is disconnected by hand or is removed. A drop
/// shows "Reconnecting (n)" for five tries, then why the last one failed ("Connection lost" when
/// that has no words of its own); a first connect shows its failure. Connected hosts are pinged every 15 s, so a connection that went silent (the host
/// slept, a relay tunnel vanished) is noticed and retried. Waking, a network change or Fugue
/// coming forward tries waiting hosts at once and pings connected ones (`nudge`).
@MainActor
final class RemoteHostManager: ObservableObject {
    static let shared = RemoteHostManager(followsLocalServer: true)

    private static let defaultsKey = "remoteHosts"
    private let defaults: UserDefaults
    private let ioQueue = DispatchQueue(label: "local.fugue.remote-hosts", qos: .userInitiated, attributes: .concurrent)

    @Published private(set) var hosts: [RemoteHostRecord] = []
    @Published private(set) var states: [UUID: RemoteHostConnectionState] = [:]
    @Published private(set) var isPresentingAddSheet = false

    private var clients: [UUID: FugueServerClient] = [:]
    private var eventTokens: [UUID: UUID] = [:]
    private var reconnectTimers: [UUID: Task<Void, Never>] = [:]
    private var intentionallyDisconnected: Set<UUID> = []
    private var connectGeneration: [UUID: UInt64] = [:]

    /// A host's run of failed tries since it was last connected.
    private struct RetryStreak {
        var attempt = 0
        /// It began with a connected host dropping (shown as "Reconnecting (n)" at first).
        var afterDrop: Bool
        var lastAttempt = Date.distantPast
    }
    private var retryStreaks: [UUID: RetryStreak] = [:]
    /// Hosts with a heartbeat ping out.
    private var pinging: Set<UUID> = []
    private var heartbeat: Task<Void, Never>?
    private var lastNudgePing = Date.distantPast
    private var triggers: FugueReconnectTriggers?

    /// Wired by `AppDelegate` so connected remote hosts sync sessions into open windows.
    var onRemoteHostConnected: ((RemoteHostRecord, FugueServerClient, [ServerSessionSnapshotDTO], Bool) -> Void)?
    var onRemoteHostDisconnected: ((UUID) -> Void)?
    /// The last argument says whether to show the session and bring Fugue forward.
    var onRemoteHostSessionAdded: ((RemoteHostRecord, FugueServerClient, ServerSessionSnapshotDTO, Bool) -> Void)?
    private var sessionCreationCompletions: [UUID: @MainActor (Result<UUID, Error>) -> Void] = [:]
    var onRemoteHostUpdated: ((RemoteHostRecord) -> Void)?

    /// This Mac's server when it keeps the host list; nil: the list is the defaults' alone.
    private(set) var registry: FugueServerClient?
    private var registryEventToken: UUID?
    private var registryObservation: NSObjectProtocol?
    /// Hosts that appear in the server's list (added by Deck, the CLI or a Web Shell page) are
    /// connected, as `fugue-server` connects them for its Web Shell, once the launch has connected
    /// the saved hosts or once the server's first list has been taken. A launch that skips the
    /// saved hosts (`--debug-socket`, `--cwd`, `--demo`, `--qa`) used to leave every later host
    /// listed but unconnected until Reconnect, while the Web Shell showed it connected.
    private var connectsNewHosts = false

    init(defaults: UserDefaults = .app, followsLocalServer: Bool = false) {
        self.defaults = defaults
        loadPersistedHosts()
        if followsLocalServer, NSClassFromString("XCTestCase") == nil {
            registryObservation = NotificationCenter.default.addObserver(
                forName: FugueServerRuntime.didConnectNotification, object: nil, queue: .main
            ) { [weak self] note in
                let client = note.object as? FugueServerClient
                MainActor.assumeIsolated { self?.attachRegistry(client) }
            }
            if let client = FugueServerRuntime.shared, client.isConnected {
                attachRegistry(client)
            }
            triggers = FugueReconnectTriggers { [weak self] _ in self?.nudge() }
        }
    }

    /// The number of the try a host waiting to reconnect is on, nil when none is due (tests).
    func retryAttempt(for hostID: UUID) -> Int? {
        reconnectTimers[hostID] == nil ? nil : retryStreaks[hostID]?.attempt
    }

    func host(withID id: UUID) -> RemoteHostRecord? {
        hosts.first(where: { $0.id == id })
    }

    /// Hosts without a connection, whether failed, waiting to retry or trying right now. A host
    /// being tried counts: it used to be in no list, so it vanished from the sidebar for the seconds
    /// a first connect or a click on Reconnect took.
    var unconnectedHosts: [RemoteHostRecord] {
        hosts.filter { !state(for: $0.id).isConnected }
    }

    var connectedHosts: [RemoteHostRecord] {
        hosts.filter { states[$0.id]?.isConnected == true }
    }

    func client(for hostID: UUID) -> FugueServerClient? {
        clients[hostID]
    }

    func state(for hostID: UUID) -> RemoteHostConnectionState {
        states[hostID] ?? .disconnected(nil)
    }

    func presentAddRemoteHostSheet() {
        isPresentingAddSheet = true
    }

    func dismissAddRemoteHostSheet() {
        isPresentingAddSheet = false
    }

    func connectSavedHostsOnLaunch() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        connectsNewHosts = true
        ioQueue.async { FugueServerClient.reapOrphanedSSHTunnels() }
        for host in hosts {
            connect(host: host, createIfEmpty: false, selectAfterConnect: false)
        }
    }

    /// Validates, connects, persists, and attaches a new remote Fugue host.
    func addAndConnect(
        rawAddress: String,
        token: String?,
        label: String?,
        completion: @escaping @MainActor (Result<RemoteHostRecord, Error>) -> Void
    ) {
        switch ParsedRemoteHostAddress.parse(rawAddress) {
        case .failure(let err):
            completion(.failure(err))
            return
        case .success(let parsed):
            let effectiveToken = (token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? token?.trimmingCharacters(in: .whitespacesAndNewlines)
                : parsed.extractedToken
            let cleanLabel = (label?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? label!.trimmingCharacters(in: .whitespacesAndNewlines)
                : parsed.displayHost

            // Reuse existing record if same normalized address already exists
            let record: RemoteHostRecord
            if let existing = hosts.first(where: { $0.address == parsed.normalizedAddress }) {
                var updated = existing
                updated.label = cleanLabel
                updated.token = effectiveToken
                record = updated
            } else {
                record = RemoteHostRecord(
                    id: UUID(),
                    label: cleanLabel,
                    address: parsed.normalizedAddress,
                    kind: parsed.kind,
                    token: effectiveToken
                )
            }

            states[record.id] = .connecting
            let registry = activeRegistry
            ioQueue.async { [weak self] in
                do {
                    let (client, info, sessions) = try Self.establishConnection(record: record, parsed: parsed)
                    // Saved on the server once it answers; the server may already have it.
                    var saved = record
                    if let registry {
                        do {
                            if let stored = try registry.remoteHostsAdd(record).record { saved = stored }
                        } catch {
                            client.disconnect()
                            throw error
                        }
                    }
                    if saved.id != record.id {
                        client.remoteHostID = saved.id
                    }
                    Task { @MainActor in
                        guard let self else {
                            client.disconnect()
                            return
                        }
                        if saved.id != record.id {
                            self.states.removeValue(forKey: record.id)
                        }
                        self.upsertRecord(saved)
                        self.installConnectedClient(
                            record: saved,
                            client: client,
                            info: info,
                            sessions: sessions,
                            createIfEmpty: true,
                            selectAfterConnect: true
                        )
                        completion(.success(saved))
                    }
                } catch {
                    Task { @MainActor in
                        self?.states.removeValue(forKey: record.id)
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    /// Updates an existing saved remote host's name and/or endpoint.
    /// Renaming alone (`address`, `token`, and `kind` unchanged) applies locally with no reconnect.
    func updateHost(
        hostID: UUID,
        rawAddress: String,
        token: String?,
        label: String,
        completion: @escaping @MainActor (Result<RemoteHostRecord, Error>) -> Void
    ) {
        guard let existing = hosts.first(where: { $0.id == hostID }) else {
            completion(.failure(RemoteHostParseError.hostNotFound))
            return
        }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanLabel.isEmpty else {
            completion(.failure(RemoteHostParseError.emptyHostName))
            return
        }
        switch ParsedRemoteHostAddress.parse(rawAddress) {
        case .failure(let err):
            completion(.failure(err))
            return
        case .success(let parsed):
            if hosts.contains(where: { $0.id != hostID && $0.address == parsed.normalizedAddress }) {
                completion(.failure(RemoteHostParseError.duplicateHost))
                return
            }
            let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveToken = (trimmedToken?.isEmpty == false) ? trimmedToken : parsed.extractedToken
            let updated = RemoteHostRecord(
                id: existing.id,
                label: cleanLabel,
                address: parsed.normalizedAddress,
                kind: parsed.kind,
                token: effectiveToken
            )
            let existingCanonicalAddress: String = {
                if case .success(let prevParsed) = ParsedRemoteHostAddress.parse(existing.address) {
                    return prevParsed.normalizedAddress
                }
                return existing.address
            }()
            let endpointChanged = (updated.address != existingCanonicalAddress)
                || ((updated.token ?? "") != (existing.token ?? ""))
                || (updated.kind != existing.kind)

            if !endpointChanged {
                let apply = { [weak self] in
                    guard let self else { return }
                    self.upsertRecord(updated)
                    if let client = self.clients[hostID] {
                        client.remoteHostName = updated.displayName
                    }
                    self.onRemoteHostUpdated?(updated)
                    completion(.success(updated))
                }
                guard let registry = activeRegistry else {
                    apply()
                    return
                }
                ioQueue.async {
                    let result = Result { try registry.remoteHostsUpdate(updated) }
                    Task { @MainActor in
                        switch result {
                        case .success: apply()
                        case .failure(let error): completion(.failure(error))
                        }
                    }
                }
                return
            }

            let previousState = states[hostID]
            reconnectTimers[hostID]?.cancel()
            reconnectTimers.removeValue(forKey: hostID)
            intentionallyDisconnected.remove(hostID)
            states[hostID] = .connecting

            let registry = activeRegistry
            ioQueue.async { [weak self] in
                do {
                    let (client, info, sessions) = try Self.establishConnection(record: updated, parsed: parsed)
                    if let registry {
                        do {
                            _ = try registry.remoteHostsUpdate(updated)
                        } catch {
                            client.disconnect()
                            throw error
                        }
                    }
                    Task { @MainActor in
                        guard let self, self.hosts.contains(where: { $0.id == hostID }) else {
                            client.disconnect()
                            return
                        }
                        self.upsertRecord(updated)
                        self.onRemoteHostUpdated?(updated)
                        self.installConnectedClient(
                            record: updated,
                            client: client,
                            info: info,
                            sessions: sessions,
                            createIfEmpty: false,
                            selectAfterConnect: false
                        )
                        completion(.success(updated))
                    }
                } catch {
                    Task { @MainActor in
                        guard let self else { return }
                        if let previousState {
                            self.states[hostID] = previousState
                        } else {
                            self.states.removeValue(forKey: hostID)
                        }
                        completion(.failure(error))
                    }
                }
            }
        }
    }

    func reconnect(hostID: UUID) {
        guard let host = hosts.first(where: { $0.id == hostID }) else { return }
        intentionallyDisconnected.remove(hostID)
        connect(host: host, createIfEmpty: false, selectAfterConnect: false)
    }

    /// Checks every host now (the Mac woke, its network changed, Fugue came forward): hosts
    /// waiting to retry try at once, unless they tried in the last few seconds, and connected
    /// hosts are pinged.
    func nudge() {
        let gap = FugueReconnectPolicy.nudgeMinGap
        for (id, streak) in retryStreaks where reconnectTimers[id] != nil && Date().timeIntervalSince(streak.lastAttempt) >= gap {
            guard let host = hosts.first(where: { $0.id == id }), !intentionallyDisconnected.contains(id) else { continue }
            connect(host: host, createIfEmpty: false, selectAfterConnect: false, retrying: true)
        }
        if Date().timeIntervalSince(lastNudgePing) >= gap {
            lastNudgePing = Date()
            pingConnectedHosts()
        }
    }

    func disconnect(hostID: UUID, reason: String? = nil) {
        connectGeneration[hostID, default: 0] &+= 1
        intentionallyDisconnected.insert(hostID)
        reconnectTimers[hostID]?.cancel()
        reconnectTimers.removeValue(forKey: hostID)
        retryStreaks.removeValue(forKey: hostID)
        teardownClient(hostID: hostID)
        states[hostID] = .disconnected(reason)
        onRemoteHostDisconnected?(hostID)
    }

    func remove(hostID: UUID) {
        connectGeneration[hostID, default: 0] &+= 1
        intentionallyDisconnected.insert(hostID)
        reconnectTimers[hostID]?.cancel()
        reconnectTimers.removeValue(forKey: hostID)
        retryStreaks.removeValue(forKey: hostID)
        teardownClient(hostID: hostID)
        hosts.removeAll { $0.id == hostID }
        states.removeValue(forKey: hostID)
        persistHosts()
        onRemoteHostDisconnected?(hostID)
        if let registry = activeRegistry {
            ioQueue.async {
                do {
                    try registry.remoteHostsRemove(id: hostID)
                } catch {
                    fputs("Fugue: could not remove the remote host from fugue-server (\(error.localizedDescription))\n", stderr)
                }
            }
        }
    }

    // MARK: - The server's host list (`remote_hosts.v1`)

    /// Follows `client`'s host list when it keeps one: hands it the hosts saved here (once),
    /// loads its list and follows its changes. `completion` gets whether it now does.
    func attachRegistry(_ client: FugueServerClient?, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard let client, client.isConnected else {
            completion?(false)
            return
        }
        if client === registry {
            completion?(true)
            return
        }
        let localHosts = hosts
        ioQueue.async { [weak self] in
            guard client.supportsRemoteHostRegistry(),
                  (try? client.remoteHostsImportTerminalHosts(localHosts)) != nil,
                  let list = try? client.remoteHostsList() else {
                Task { @MainActor in completion?(false) }
                return
            }
            Task { @MainActor in
                guard let self else { return }
                self.detachRegistry()
                self.registry = client
                self.registryEventToken = client.addEventHandler { [weak self, weak client] event, _ in
                    guard event.event == FugueServerClient.remoteHostsChangedEvent else { return }
                    Task { @MainActor in
                        guard let self, let client, client === self.registry else { return }
                        self.refreshFromRegistry()
                    }
                }
                self.applyRegistryList(list.hosts)
                // The first list holds the hosts the launch decides about; any host the server
                // lists after this was added by another client and is connected at once.
                self.connectsNewHosts = true
                completion?(true)
            }
        }
    }

    /// The server's list while its connection is up; a lost connection falls back to the
    /// defaults' list until the server is attached again.
    private var activeRegistry: FugueServerClient? {
        guard let registry else { return nil }
        if registry.isConnected { return registry }
        detachRegistry()
        return nil
    }

    /// Back to the defaults' list (the server went away or was replaced).
    func detachRegistry() {
        if let token = registryEventToken, let registry {
            registry.removeEventHandler(token)
        }
        registryEventToken = nil
        registry = nil
    }

    /// Loads the server's list again (another client changed it).
    func refreshFromRegistry(completion: (@MainActor () -> Void)? = nil) {
        guard let registry else {
            completion?()
            return
        }
        ioQueue.async { [weak self] in
            let list = try? registry.remoteHostsList()
            Task { @MainActor in
                guard let self else { return }
                if let list, registry === self.registry {
                    self.applyRegistryList(list.hosts)
                } else if !registry.isConnected, registry === self.registry {
                    self.detachRegistry()
                }
                completion?()
            }
        }
    }

    /// Makes the server's list the saved hosts: hosts gone are disconnected, new ones connected
    /// (after launch), renamed ones relabelled, and a connected host whose address or token
    /// another client changed reconnects. A host this Terminal is connecting is left to it.
    func applyRegistryList(_ dtos: [ServerRemoteHostDTO]) {
        let incoming = dtos.compactMap(\.record)
        let previous = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        let incomingIDs = Set(incoming.map(\.id))
        for old in hosts where !incomingIDs.contains(old.id) {
            connectGeneration[old.id, default: 0] &+= 1
            intentionallyDisconnected.insert(old.id)
            reconnectTimers[old.id]?.cancel()
            reconnectTimers.removeValue(forKey: old.id)
            retryStreaks.removeValue(forKey: old.id)
            teardownClient(hostID: old.id)
            states.removeValue(forKey: old.id)
            onRemoteHostDisconnected?(old.id)
        }
        hosts = incoming
        persistHosts()
        for record in incoming {
            guard let old = previous[record.id] else {
                if states[record.id] == nil {
                    states[record.id] = .disconnected(nil)
                    if connectsNewHosts {
                        connect(host: record, createIfEmpty: false, selectAfterConnect: false)
                    }
                }
                continue
            }
            if old == record { continue }
            let endpointChanged = old.address != record.address || old.token != record.token || old.kind != record.kind
            if endpointChanged, states[record.id]?.isConnected == true || reconnectTimers[record.id] != nil {
                connect(host: record, createIfEmpty: false, selectAfterConnect: false)
            } else if old.label != record.label {
                clients[record.id]?.remoteHostName = record.displayName
                onRemoteHostUpdated?(record)
            }
        }
    }

    func disconnectAllForShutdown() {
        for id in Array(clients.keys) + Array(reconnectTimers.keys) {
            intentionallyDisconnected.insert(id)
            reconnectTimers[id]?.cancel()
            teardownClient(hostID: id)
        }
        reconnectTimers.removeAll()
        retryStreaks.removeAll()
        heartbeat?.cancel()
        heartbeat = nil
    }

    private func existingSessionNames(for hostID: UUID, extra: [ServerSessionSnapshotDTO] = []) -> Set<String> {
        var names = Set<String>(extra.map(\.label).filter { !$0.isEmpty })
        if let delegate = NSApp?.delegate as? AppDelegate {
            for model in delegate.allLiveModels where !model.isClosed && model.remoteHostID == hostID {
                names.insert(model.workspaceName)
            }
        }
        return names
    }

    /// Makes a session on a connected host. `select` shows it in its window and brings Fugue
    /// forward, as New Session does; `completion` gets the session's id once it is in a window, or
    /// the host's error. Returns false, doing nothing, when the host is not connected.
    @discardableResult
    func createSession(
        on hostID: UUID, label: String? = nil, cwd: String? = nil, select: Bool = true,
        completion: (@MainActor (Result<UUID, Error>) -> Void)? = nil
    ) -> Bool {
        guard let record = hosts.first(where: { $0.id == hostID }),
              let client = clients[hostID], client.isConnected else { return false }
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveLabel = (trimmed?.isEmpty == false)
            ? trimmed!
            : WorkspaceSlug.nextDefault(avoiding: existingSessionNames(for: hostID))
        // Kept here, on the main actor, while the host makes the session.
        let token = UUID()
        if let completion { sessionCreationCompletions[token] = completion }
        ioQueue.async { [weak self] in
            let result = Result<ServerSessionSnapshotDTO, Error>(catching: { try client.createSession(label: effectiveLabel, cwd: cwd) })
            let info = (try? result.get()) == nil ? nil : try? client.fetchServerInfo(timeout: 2.0)
            Task { @MainActor in
                guard let self else { return }
                let completion = self.sessionCreationCompletions.removeValue(forKey: token)
                switch result {
                case .success(let dto):
                    if let info { self.states[hostID] = .connected(info) }
                    self.onRemoteHostSessionAdded?(record, client, dto, select)
                    completion?(.success(dto.uuid))
                case .failure(let error):
                    completion?(.failure(error))
                }
            }
        }
        return true
    }

    /// Creates a new session on `hostID` immediately when connected; otherwise reconnects
    /// the host first and creates a fresh session once the connection comes up.
    func createSessionOrReconnect(on hostID: UUID, label: String? = nil, cwd: String? = nil) {
        guard let record = hosts.first(where: { $0.id == hostID }) else { return }
        if let client = clients[hostID], client.isConnected {
            createSession(on: hostID, label: label, cwd: cwd)
        } else {
            connect(host: record, createIfEmpty: true, selectAfterConnect: true, forceCreateSession: true)
        }
    }

    // MARK: - Internal Connection Lifecycle

    /// - Parameter retrying: a retry of a host already shown as reconnecting or disconnected,
    ///   which keeps showing so while it tries (no "Connecting…" every minute).
    private func connect(
        host: RemoteHostRecord,
        createIfEmpty: Bool,
        selectAfterConnect: Bool,
        forceCreateSession: Bool = false,
        retrying: Bool = false
    ) {
        reconnectTimers.removeValue(forKey: host.id)?.cancel()
        guard case .success(let parsed) = ParsedRemoteHostAddress.parse(host.address) else {
            states[host.id] = .disconnected(L("Invalid host address"))
            return
        }
        intentionallyDisconnected.remove(host.id)
        let gen = connectGeneration[host.id, default: 0] &+ 1
        connectGeneration[host.id] = gen
        retryStreaks[host.id]?.lastAttempt = Date()
        if case .reconnecting = states[host.id] {
            // keep reconnecting state
        } else if !retrying {
            states[host.id] = .connecting
        }

        ioQueue.async { [weak self] in
            do {
                let (client, info, sessions) = try Self.establishConnection(record: host, parsed: parsed)
                Task { @MainActor in
                    guard let self else {
                        client.disconnect()
                        return
                    }
                    guard self.connectGeneration[host.id] == gen,
                          self.hosts.contains(where: { $0.id == host.id }),
                          !self.intentionallyDisconnected.contains(host.id) else {
                        client.disconnect()
                        return
                    }
                    self.installConnectedClient(
                        record: host,
                        client: client,
                        info: info,
                        sessions: sessions,
                        createIfEmpty: createIfEmpty,
                        selectAfterConnect: selectAfterConnect,
                        forceCreateSession: forceCreateSession
                    )
                }
            } catch {
                Task { @MainActor in
                    guard let self,
                          self.connectGeneration[host.id] == gen,
                          self.hosts.contains(where: { $0.id == host.id }),
                          !self.intentionallyDisconnected.contains(host.id) else { return }
                    self.retryLater(hostID: host.id, reason: error.localizedDescription)
                }
            }
        }
    }

    private func installConnectedClient(
        record: RemoteHostRecord,
        client: FugueServerClient,
        info: ServerInfoDTO,
        sessions: [ServerSessionSnapshotDTO],
        createIfEmpty: Bool,
        selectAfterConnect: Bool,
        forceCreateSession: Bool = false
    ) {
        teardownClient(hostID: record.id)
        reconnectTimers[record.id]?.cancel()
        reconnectTimers.removeValue(forKey: record.id)
        retryStreaks.removeValue(forKey: record.id)
        intentionallyDisconnected.remove(record.id)

        clients[record.id] = client
        states[record.id] = .connected(info)
        startHeartbeat()

        client.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.handleUnexpectedDisconnect(hostID: record.id)
            }
        }

        eventTokens[record.id] = client.addEventHandler { [weak self] event, _ in
            switch event.event {
            case "session.created":
                Task { @MainActor in
                    self?.refreshRemoteHostSessions(hostID: record.id)
                }
            case "session.closed":
                // The server sends `session.closed` (it never sent the `session.destroyed` this
                // used to wait for), and the refresh only adds sessions: a session closed on the
                // host stayed listed here.
                guard let sessionID = event.session_id else { return }
                Task { @MainActor in
                    ServerSessionFollower.shared.remoteSessionClosed(sessionID, client: client)
                }
            default:
                return
            }
        }

        if forceCreateSession || (sessions.isEmpty && createIfEmpty) {
            let initialLabel = WorkspaceSlug.nextDefault(avoiding: existingSessionNames(for: record.id, extra: sessions))
            ioQueue.async { [weak self] in
                let created = try? client.createSession(label: initialLabel)
                let freshInfo = (try? client.fetchServerInfo(timeout: 2.0)) ?? info
                Task { @MainActor in
                    guard let self else { return }
                    self.states[record.id] = .connected(freshInfo)
                    if !sessions.isEmpty {
                        self.onRemoteHostConnected?(record, client, sessions, false)
                    }
                    if let created {
                        self.onRemoteHostSessionAdded?(record, client, created, true)
                    } else if sessions.isEmpty {
                        self.onRemoteHostConnected?(record, client, [], selectAfterConnect)
                    }
                }
            }
        } else {
            onRemoteHostConnected?(record, client, sessions, selectAfterConnect)
        }
    }

    private func refreshRemoteHostSessions(hostID: UUID) {
        guard let record = hosts.first(where: { $0.id == hostID }),
              let client = clients[hostID], client.isConnected else { return }
        ioQueue.async { [weak self] in
            let (stateResult, infoResult) = Self.fetchStateAndInfoConcurrently(client: client, infoTimeout: 2.0)
            guard case .success(let stateSnap) = stateResult,
                  case .success(let info) = infoResult else { return }
            Task { @MainActor in
                guard let self else { return }
                self.states[hostID] = .connected(info)
                self.onRemoteHostConnected?(record, client, stateSnap.sessions, false)
            }
        }
    }

    private func handleUnexpectedDisconnect(hostID: UUID) {
        guard hosts.contains(where: { $0.id == hostID }),
              !intentionallyDisconnected.contains(hostID) else { return }
        teardownClient(hostID: hostID)
        onRemoteHostDisconnected?(hostID)
        retryStreaks[hostID] = RetryStreak(afterDrop: true)
        retryLater(hostID: hostID, reason: nil)
    }

    /// After a failed try (or a drop): shows why, and tries again after the policy's wait, for as
    /// long as the host is saved and not disconnected by hand.
    private func retryLater(hostID: UUID, reason: String?) {
        guard hosts.contains(where: { $0.id == hostID }),
              !intentionallyDisconnected.contains(hostID) else { return }
        var streak = retryStreaks[hostID] ?? RetryStreak(afterDrop: false)
        streak.attempt += 1
        retryStreaks[hostID] = streak
        if streak.afterDrop, streak.attempt <= FugueReconnectPolicy.shownAttempts {
            states[hostID] = .reconnecting(attempt: streak.attempt, reason: reason)
        } else {
            let unexplained = reason == nil || reason == FugueServerError.notConnected.localizedDescription
            states[hostID] = .disconnected(streak.afterDrop && unexplained ? L("Connection lost") : reason)
        }
        let delay = FugueReconnectPolicy.jitteredDelay(attempt: streak.attempt)
        reconnectTimers[hostID]?.cancel()
        reconnectTimers[hostID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self,
                  let host = self.hosts.first(where: { $0.id == hostID }),
                  !self.intentionallyDisconnected.contains(hostID) else { return }
            self.connect(host: host, createIfEmpty: false, selectAfterConnect: false, retrying: true)
        }
    }

    /// Pings each connected host every `FugueReconnectPolicy.heartbeatInterval` while any is.
    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        heartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(FugueReconnectPolicy.heartbeatInterval * 1_000_000_000))
                guard let self, !Task.isCancelled else { return }
                if self.clients.isEmpty {
                    self.heartbeat = nil
                    return
                }
                self.pingConnectedHosts()
            }
        }
    }

    /// One `server.ping` per connected host (one out at a time): a host that does not answer in
    /// time is dropped, which retries it. An error answer is an answer: the host is there.
    private func pingConnectedHosts() {
        let timeout = FugueReconnectPolicy.heartbeatTimeout
        for (id, client) in clients where client.isConnected && !pinging.contains(id) {
            pinging.insert(id)
            ioQueue.async { [weak self] in
                var silent = false
                do {
                    _ = try client.callRaw(method: "server.ping", timeout: timeout)
                } catch FugueServerError.rpcTimeout {
                    silent = true
                } catch {}
                Task { @MainActor in
                    guard let self else { return }
                    self.pinging.remove(id)
                    if silent, self.clients[id] === client {
                        // Its `onDisconnect` retries it.
                        client.disconnect()
                    }
                }
            }
        }
    }

    private func teardownClient(hostID: UUID) {
        if let token = eventTokens.removeValue(forKey: hostID), let client = clients[hostID] {
            client.removeEventHandler(token)
        }
        if let client = clients.removeValue(forKey: hostID) {
            client.onDisconnect = nil
            client.disconnect()
        }
    }

    private nonisolated static func fetchStateAndInfoConcurrently(
        client: FugueServerClient,
        infoTimeout: TimeInterval
    ) -> (Result<ServerStateSnapshotDTO, Error>, Result<ServerInfoDTO, Error>) {
        final class Box<T>: @unchecked Sendable {
            var value: T
            init(_ value: T) { self.value = value }
        }
        let infoBox = Box<Result<ServerInfoDTO, Error>>(.failure(FugueServerError.notConnected))
        let stateBox = Box<Result<ServerStateSnapshotDTO, Error>>(.failure(FugueServerError.notConnected))
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            infoBox.value = Result { try client.fetchServerInfo(timeout: infoTimeout) }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stateBox.value = Result { try client.fetchState() }
            group.leave()
        }
        group.wait()
        return (stateBox.value, infoBox.value)
    }

    private nonisolated static func establishConnection(
        record: RemoteHostRecord,
        parsed: ParsedRemoteHostAddress
    ) throws -> (FugueServerClient, ServerInfoDTO, [ServerSessionSnapshotDTO]) {
        let client = FugueServerClient(remoteHostID: record.id, remoteHostName: record.displayName)
        switch parsed.kind {
        case .ssh:
            guard let target = parsed.sshTarget else {
                throw RemoteHostParseError.invalidSSH
            }
            try client.connectSSH(sshTarget: target, port: parsed.sshPort, timeout: 15.0, verifyPing: false)
        case .http, .https:
            guard let wsURL = parsed.wsURL else {
                throw RemoteHostParseError.invalidURL
            }
            try client.connectWebSocket(wsURL: wsURL, bearerToken: record.token, timeout: 8.0, verifyPing: false)
        case .unixSocket:
            guard let socketPath = parsed.socketPath else {
                throw RemoteHostParseError.invalidSocket
            }
            var st = stat()
            guard stat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw RemoteHostParseError.notASocket(socketPath)
            }
            guard client.connectUnixSocket(path: socketPath) else {
                throw FugueServerError.notConnected
            }
        }
        // Fetch server.info and server.state concurrently in 1 RTT instead of 3 sequential RTTs.
        let (stateResult, infoResult) = fetchStateAndInfoConcurrently(client: client, infoTimeout: 5.0)
        do {
            let info = try infoResult.get()
            let stateSnap = try stateResult.get()
            return (client, info, stateSnap.sessions)
        } catch {
            client.disconnect()
            throw error
        }
    }

    // MARK: - Persistence

    private func upsertRecord(_ record: RemoteHostRecord) {
        if let idx = hosts.firstIndex(where: { $0.id == record.id }) {
            hosts[idx] = record
        } else {
            hosts.append(record)
        }
        persistHosts()
    }

    private func loadPersistedHosts() {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([RemoteHostRecord].self, from: data) else {
            hosts = []
            return
        }
        hosts = decoded
        for host in hosts {
            states[host.id] = .disconnected(nil)
        }
    }

    private func persistHosts() {
        if let data = try? JSONEncoder().encode(hosts) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
