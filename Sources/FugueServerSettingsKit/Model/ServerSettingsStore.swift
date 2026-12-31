import Foundation
import SwiftUI

/// The server-level settings of one fugue-server, read and written only through its RPCs.
///
/// Every client keeps the same single copy: the server's. A change made here is sent at once and
/// read back; a change made anywhere else (the Terminal app, Deck, the menu bar helper, the
/// `fugue` CLI, a phone) arrives as E1 `settings.changed {area, revision}` (or
/// `remote_hosts.changed`) and the store reads that area again. A server without E1
/// (`settings_events.v1`) is read again every few seconds while the settings are shown.
@MainActor
public final class ServerSettingsStore: ObservableObject {
    public enum Connection: Equatable {
        case idle, connecting, connected
        case failed(String)
    }

    public struct Options {
        /// The `fugue` CLI path the agent integrations name (the Terminal app's
        /// `Contents/Resources/bin/fugue`), so every app installs the same hooks; nil: the
        /// server's own default.
        public var integrationCLIPath: String?
        /// How often a server without E1 is read again.
        public var pollInterval: TimeInterval
        /// Reads every area on `start`; tests turn it off to read one area at a time.
        public var loadsEverythingOnStart: Bool
        /// The home folder the agent integrations go in; nil: the server's user's (tests give a
        /// scratch folder).
        public var integrationRoot: String?
        /// Whether `integrationRoot` is a project (the integrations go in its `.claude` and so
        /// on, not in a home folder), as the Terminal's Debug builds on a scratch state do; nil:
        /// the server's default (a home folder).
        public var integrationProject: Bool?
        /// The bot's avatar as the Terminal app caches it on this Mac
        /// (`~/Library/Application Support/Fugue/feishu-bot-avatar.png`), shown beside the bot's
        /// name; nil (tests) draws the Feishu mark.
        public var botAvatarPath: String?
        /// Where the Terminal app caches the bot's avatar for this user (the file is there once
        /// the Terminal has shown the bot).
        public static var terminalBotAvatarPath: String {
            let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory()
            return (home as NSString).appendingPathComponent("Library/Application Support/Fugue/feishu-bot-avatar.png")
        }
        /// Has this Mac's menu bar helper ask macOS for a permission (true when it was reached),
        /// for a server on this Mac that prompts itself (before `permissions.helper.v1`): macOS
        /// shows a background process no prompt. Tests give a recorder.
        public var askLocalHelper: @MainActor (FugueServerHelper.PermissionRequest) -> Bool

        public init(integrationCLIPath: String? = nil, pollInterval: TimeInterval = 4, loadsEverythingOnStart: Bool = true,
                    integrationRoot: String? = nil, integrationProject: Bool? = nil, botAvatarPath: String? = nil,
                    askLocalHelper: @escaping @MainActor (FugueServerHelper.PermissionRequest) -> Bool = { FugueServerHelper.requestPermission($0) }) {
            self.integrationCLIPath = integrationCLIPath
            self.pollInterval = pollInterval
            self.loadsEverythingOnStart = loadsEverythingOnStart
            self.integrationRoot = integrationRoot
            self.integrationProject = integrationProject
            self.botAvatarPath = botAvatarPath
            self.askLocalHelper = askLocalHelper
        }
    }

    public let transport: ServerSettingsTransport
    public let options: Options

    @Published public private(set) var connection: Connection = .idle
    @Published public private(set) var features: [String] = []
    @Published public private(set) var info: ServerInfoDTO?
    @Published public private(set) var config: ServerConfigReplyDTO?
    @Published public private(set) var webShell: WebShellStatusDTO?
    @Published public private(set) var feishuConfig: FeishuConfigDocument?
    @Published public private(set) var feishuStatus: FeishuStatusDTO?
    @Published private(set) var triggerStatus: PersonalTriggerStatus?
    @Published public private(set) var schedules: ScheduleStateDTO?
    @Published public private(set) var grants: [FeishuGrantDTO] = []
    /// The Feishu user OAuth the server hosts (`fugue feishu auth status` through `feishu.cli`,
    /// feature `feishu_oauth.v1`); nil until read or on a server without it.
    @Published public internal(set) var userOAuth: FeishuUserOAuthStatus?
    /// The bot's granted permissions (`feishu.permissions.audit`, `feishu_permissions.v1`).
    @Published public internal(set) var permissionAudit: FeishuPermissionAudit?
    @Published public internal(set) var auditingPermissions = false
    /// The work calendars scheduled tasks can follow, and the China calendar's auto-update.
    @Published public internal(set) var workCalendars: [WorkCalendarDTO] = []
    /// The scheduled tasks whose work calendar has run out (see `reloadExpiredTaskCalendars`).
    @Published public internal(set) var expiredCalendarTaskIDs: Set<String> = []
    /// The group chats the bot is in (`fugue feishu chats`), for the target pickers; read when a
    /// page asks (`refreshFeishuChats`).
    @Published public internal(set) var feishuChats: [FeishuChatDTO] = []
    @Published public internal(set) var calendarAutoUpdate: WorkCalendarAutoUpdateDTO?
    @Published public private(set) var integrations: AgentIntegrationReportDTO?
    /// What the last install or removal here left as it was and why (`conflicts`); empty when it left
    /// nothing. Not one of `errors`: the rest was done, and reading the area again keeps it.
    @Published public private(set) var integrationsLeft = ""
    /// The commands registered for coding agents, and what the last check of each said since the
    /// store was made (`ServerSettingsStore+AgentCommands`).
    @Published public private(set) var agentCommands: [AgentCommandDTO] = []
    @Published public internal(set) var agentCommandChecks: [String: AgentCommandCheckDTO] = [:]
    @Published public internal(set) var checkingAgentCommands: Set<String> = []
    /// The agents whose config folder the server can read off their process.
    @Published public private(set) var agentsWithCheckedConfigDir: Set<String> = []
    /// The system permissions the server's terminals get (`server.permissions`); nil until read
    /// or from a server without `permissions.v1`.
    @Published public private(set) var permissions: ServerPermissionsDTO?
    /// The permission whose request is in flight.
    @Published public private(set) var requestingPermission: ServerPermissionKind?
    @Published public private(set) var remoteHosts: [RemoteHostDTO] = []
    @Published public private(set) var relayNodes: [RelayNodeDTO] = []
    @Published public private(set) var relayNodesError: String?
    @Published public private(set) var loadingRelayNodes = false
    /// The areas with a change in flight (a switch shows a spinner).
    @Published public private(set) var busy: Set<ServerSettingsArea> = []
    /// The last failure per area, shown under its card.
    @Published public var errors: [ServerSettingsArea: String] = [:]
    /// The last `settings.changed` revision heard per area.
    @Published public private(set) var revisions: [ServerSettingsArea: UInt64] = [:]
    /// How many times each area was read (tests follow refreshes with it).
    @Published public private(set) var loads: [ServerSettingsArea: Int] = [:]
    /// Every area has been read once since the store was made (a page scrolled to a setting
    /// before that would move again as the rows above it arrive).
    @Published public private(set) var hasReadEverything = false

    private var pollTask: Task<Void, Never>?
    private var started = false
    /// Hooks for tests: the relay's machine list.
    public var fetchRelayNodes: (String, String) async throws -> [RelayNodeDTO] = ServerSettingsStore.fetchRelayNodesOverHTTP

    public init(transport: ServerSettingsTransport, options: Options = Options()) {
        self.transport = transport
        self.options = options
    }

    /// This Mac's server, over its socket.
    public convenience init(localServer: LocalFugueServer = .standard(), options: Options = Options()) {
        self.init(transport: ServerSettingsSocketClient(endpoint: .unixSocket(localServer.socketPath)), options: options)
    }

    public var usesEvents: Bool { features.contains(ServerSettingsFeature.settingsEvents) }
    public func supports(_ feature: String) -> Bool { features.contains(feature) }
    public var isConnected: Bool { connection == .connected }

    // MARK: Lifecycle

    /// Connects, reads every area and follows changes. Calling it again reconnects when the
    /// connection dropped.
    public func start() async {
        if started, connection == .connected { return }
        started = true
        connection = .connecting
        transport.setEventHandler { [weak self] name, payload in
            Task { @MainActor in self?.handleEvent(name, payload: payload) }
        }
        transport.setDisconnectHandler { [weak self] in
            Task { @MainActor in self?.connection = .failed(SL("Fugue Server closed the connection")) }
        }
        do {
            try await transport.connect()
            let version = try await call("server.version")
            features = ((try? JSONSerialization.jsonObject(with: version)) as? [String: Any])?["features"] as? [String] ?? []
            connection = .connected
        } catch {
            connection = .failed(error.localizedDescription)
            return
        }
        if options.loadsEverythingOnStart {
            await reloadAll()
            if connection == .connected { hasReadEverything = true }
        }
        startPollingIfNeeded()
    }

    /// Stops following the server and closes the connection.
    public func stop() {
        pollTask?.cancel()
        pollTask = nil
        started = false
        transport.close()
        connection = .idle
    }

    private func startPollingIfNeeded() {
        pollTask?.cancel()
        pollTask = nil
        guard !usesEvents else { return }
        let interval = options.pollInterval
        pollTask = Task { @MainActor [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self, self.connection == .connected else { return }
                tick += 1
                for area in ServerSettingsArea.allCases {
                    // Asking every agent's files is slower: every third round.
                    if area == .agentIntegrations && tick % 3 != 0 { continue }
                    await self.reload(area)
                }
            }
        }
    }

    // MARK: Events

    /// E1 and `remote_hosts.changed`: the area named is read again.
    public func handleEvent(_ name: String, payload: Data) {
        switch name {
        case "settings.changed":
            guard let change = ServerSettingsChange.parse(payload) else { return }
            if let revision = change.revision { revisions[change.area] = revision }
            Task { await reload(change.area) }
        case "remote_hosts.changed":
            Task { await reload(.remoteHosts) }
        default:
            break
        }
    }

    // MARK: Reading

    func call(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 10) async throws -> Data {
        try await transport.call(method, params: params, timeout: timeout)
    }

    func decode<T: Decodable>(_ type: T.Type, _ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 10) async throws -> T {
        let data = try await call(method, params, timeout: timeout)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw ServerSettingsError.badReply(method)
        }
    }

    public func reloadAll() async {
        for area in ServerSettingsArea.allCases { await reload(area) }
    }

    /// Reads `area` from the server.
    public func reload(_ area: ServerSettingsArea) async {
        guard connection == .connected else { return }
        loads[area, default: 0] += 1
        do {
            switch area {
            case .server, .relay:
                config = try await decode(ServerConfigReplyDTO.self, "server.get_config")
                info = try await decode(ServerInfoDTO.self, "server.info")
                if area == .server { await reloadPermissions() }
                if area == .relay || relayNodes.isEmpty { refreshRelayNodes() }
            case .webshell:
                webShell = try await decode(WebShellStatusDTO.self, "webshell.status")
            case .feishu:
                let raw = try await call("feishu.get_config")
                feishuConfig = FeishuConfigDocument(raw: ((try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]) ?? [:])
                feishuStatus = try await decode(FeishuStatusDTO.self, "feishu.status")
                triggerStatus = try? await personalTriggerStatus()
                await reloadUserOAuth()
            case .feishuSchedules:
                guard supports(ServerSettingsFeature.feishuSchedules) else { return }
                schedules = try await decode(ScheduleStateDTO.self, "feishu.schedule.state")
                await reloadWorkCalendars()
            case .feishuGrants:
                guard supports(ServerSettingsFeature.feishuGrants) else { return }
                struct Reply: Decodable { var grants: [FeishuGrantDTO] }
                grants = try await decode(Reply.self, "feishu.grants.list").grants
            case .agentIntegrations:
                guard supports(ServerSettingsFeature.agentLaunch) else { return }
                integrations = try await decode(AgentIntegrationReportDTO.self, "agent.integrations.status", integrationParams(), timeout: 15)
            case .agentCommands:
                guard supports(ServerSettingsFeature.agentCommands) else { return }
                let reply = try await decode(AgentCommandListDTO.self, "agent.commands.list")
                agentCommands = reply.commands
                agentsWithCheckedConfigDir = Set(reply.config_dir_checked ?? [])
            case .remoteHosts:
                guard supports(ServerSettingsFeature.remoteHosts) else { return }
                struct Reply: Decodable { var hosts: [RemoteHostDTO] }
                remoteHosts = try await decode(Reply.self, "remote_hosts.list").hosts
            }
            if errors[area] != nil { errors[area] = nil }
        } catch {
            errors[area] = error.localizedDescription
        }
    }

    // MARK: Changing

    /// Runs `change` for `area`, then reads the area again (an older server sends no E1).
    @discardableResult
    func change(_ area: ServerSettingsArea, also: [ServerSettingsArea] = [], _ body: () async throws -> Void) async -> Bool {
        busy.insert(area)
        defer { busy.remove(area) }
        do {
            try await body()
            errors[area] = nil
            await reload(area)
            for other in also { await reload(other) }
            return true
        } catch {
            // Read back what the server kept, then say why the change was refused.
            await reload(area)
            errors[area] = error.localizedDescription
            return false
        }
    }

    // Server

    /// `server.set_config` with `patch` (`http_port`, `allow_lan`, `node_name`, relay fields…).
    @discardableResult
    public func setServerConfig(_ patch: [String: Any], area: ServerSettingsArea = .server) async -> Bool {
        await change(area, also: area == .relay ? [.webshell] : [.relay, .webshell]) {
            self.config = try await self.decode(ServerConfigReplyDTO.self, "server.set_config", patch)
        }
    }

    // Web Shell

    @discardableResult
    public func setWebShellEnabled(_ enabled: Bool) async -> Bool {
        await change(.webshell) {
            self.webShell = try await self.decode(WebShellStatusDTO.self, "webshell.set_enabled", ["enabled": enabled])
        }
    }

    @discardableResult
    public func rotateWebShell() async -> Bool {
        await change(.webshell) {
            self.webShell = try await self.decode(WebShellStatusDTO.self, "webshell.rotate")
        }
    }

    // Feishu

    /// Changes the server's Feishu settings: only `patch` (the fields the user changed) goes to
    /// the server, which merges it into the settings it has now (`feishu.update_config`, feature
    /// `feishu_config_patch.v1`; `bridge` and `schedule` key by key, a null value removing a key).
    /// A change another client made meanwhile is kept. An older server, which only replaces the
    /// settings whole, gets its current settings read right before with the patch merged in.
    @discardableResult
    public func patchFeishu(_ patch: [String: Any]) async -> Bool {
        await change(.feishu, also: [.feishuSchedules]) {
            if self.supports(ServerSettingsFeature.feishuConfigPatch) {
                _ = try await self.call("feishu.update_config", ["patch": patch])
            } else {
                let raw = try await self.call("feishu.get_config")
                let current = ((try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]) ?? [:]
                let document = FeishuConfigDocument(raw: FeishuConfigDocument.merging(patch, into: current))
                _ = try await self.call("feishu.set_config", document.forSending())
            }
        }
    }

    /// Sets one `bridge` preference (`default_launcher_agent`, `group_session_layout`, …).
    @discardableResult
    public func setFeishuBridge(_ key: String, _ value: Any) async -> Bool {
        await patchFeishu(["bridge": [key: value]])
    }

    /// Sets one `schedule` preference (`default_target`, `tab_idle_close_hours`, …); nil clears it.
    @discardableResult
    public func setFeishuSchedulePreference(_ key: String, _ value: Any?) async -> Bool {
        await patchFeishu(["schedule": [key: value ?? NSNull()]])
    }

    /// `feishu.registration.begin`: the link to show as a QR code.
    public func beginFeishuRegistration(domain: String) async throws -> (id: String, url: String, interval: Int) {
        let data = try await call("feishu.registration.begin", ["domain": domain], timeout: 25)
        let reply = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
        guard let id = reply["registration_id"] as? String, let url = reply["verification_url"] as? String else {
            throw ServerSettingsError.badReply("feishu.registration.begin")
        }
        return (id, url, (reply["interval"] as? NSNumber)?.intValue ?? 5)
    }

    /// `feishu.registration.poll {apply: true}`: the server stores the new bot itself. `brand`
    /// is the tenant's (`feishu` or `lark`) once the accounts service names it.
    public func pollFeishuRegistration(id: String) async throws -> (status: String, message: String?, brand: String?) {
        let data = try await call("feishu.registration.poll", ["registration_id": id, "apply": true], timeout: 25)
        let reply = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
        let status = reply["status"] as? String ?? "failed"
        if status == "completed" { await reload(.feishu) }
        return (status, reply["message"] as? String, reply["tenant_brand"] as? String)
    }

    @discardableResult
    public func revokeGrant(id: String?) async -> Bool {
        await change(.feishuGrants) {
            _ = try await self.call("feishu.grants.revoke", id.map { ["id": $0] } ?? ["all": true])
        }
    }

    // Scheduled tasks

    @discardableResult
    public func addScheduledTask(_ fields: [String: Any]) async -> Bool {
        await change(.feishuSchedules) { _ = try await self.call("feishu.schedule.add", fields, timeout: 20) }
    }

    @discardableResult
    public func updateScheduledTask(id: String, patch: [String: Any]) async -> Bool {
        await change(.feishuSchedules) { _ = try await self.call("feishu.schedule.update", ["id": id, "patch": patch], timeout: 20) }
    }

    @discardableResult
    public func setScheduledTaskPaused(id: String, paused: Bool) async -> Bool {
        await change(.feishuSchedules) { _ = try await self.call(paused ? "feishu.schedule.pause" : "feishu.schedule.resume", ["id": id]) }
    }

    @discardableResult
    public func deleteScheduledTask(id: String) async -> Bool {
        await change(.feishuSchedules) { _ = try await self.call("feishu.schedule.delete", ["id": id]) }
    }

    @discardableResult
    public func runScheduledTask(id: String) async -> Bool {
        await change(.feishuSchedules) { _ = try await self.call("feishu.schedule.run", ["id": id], timeout: 60) }
    }

    // Coding agents

    func integrationParams() -> [String: Any] {
        var params: [String: Any] = [:]
        if let cli = options.integrationCLIPath { params["cli"] = cli }
        if let root = options.integrationRoot { params["root"] = root }
        if let project = options.integrationProject { params["project"] = project }
        return params
    }

    /// `agent.integrations.install` (on) or `.uninstall` (off); `sessionNaming` only with install.
    /// `statusLines: false` leaves the agents' status lines as they are.
    @discardableResult
    public func setAgentIntegrations(install: Bool, sessionNaming: Bool? = nil, statusLines: Bool = true) async -> Bool {
        await change(.agentIntegrations) {
            var params = self.integrationParams()
            if install, let sessionNaming { params["session_naming"] = sessionNaming }
            if !statusLines { params["component"] = "session" }
            self.integrationsLeft = ""
            let data = try await self.call(install ? "agent.integrations.install" : "agent.integrations.uninstall", params, timeout: 20)
            self.integrationsLeft = (try? JSONDecoder().decode(AgentIntegrationReportDTO.self, from: data))?.conflicts ?? ""
        }
    }

    // Remote hosts

    @discardableResult
    public func addRemoteHost(name: String, address: String, token: String, allowPeerControl: Bool) async -> Bool {
        await change(.remoteHosts) {
            var params: [String: Any] = ["address": address, "allow_peer_control": allowPeerControl]
            if !name.isEmpty { params["name"] = name }
            if !token.isEmpty { params["token"] = token }
            _ = try await self.call("remote_hosts.add", params)
        }
    }

    /// `token`: nil keeps the saved one.
    @discardableResult
    public func updateRemoteHost(id: String, name: String, address: String, token: String?, allowPeerControl: Bool) async -> Bool {
        await change(.remoteHosts) {
            var params: [String: Any] = ["id": id, "name": name, "address": address, "allow_peer_control": allowPeerControl]
            if let token { params["token"] = token }
            _ = try await self.call("remote_hosts.update", params)
        }
    }

    @discardableResult
    public func removeRemoteHost(id: String) async -> Bool {
        await change(.remoteHosts) { _ = try await self.call("remote_hosts.remove", ["id": id]) }
    }

    // MARK: The relay's machines

    /// The relay in force, when one is on.
    public var activeRelayBaseURL: String? {
        guard let config, config.inForce.relay_enabled else { return nil }
        return try? RelayAddress.parse(config.inForce.relay_url).get().baseURL
    }

    public var relayServers: [RelayNodeDTO] {
        RelayNodeDTO.servers(relayNodes, ownTunnelID: config?.relay?.tunnel_id ?? config?.inForce.tunnel_id)
    }

    public func refreshRelayNodes() {
        guard let base = activeRelayBaseURL else {
            relayNodes = []
            relayNodesError = nil
            loadingRelayNodes = false
            return
        }
        let token = config?.inForce.relay_auth_token ?? ""
        let fetch = fetchRelayNodes
        loadingRelayNodes = true
        relayNodesError = nil
        Task { @MainActor [weak self] in
            do {
                let nodes = try await fetch(base, token)
                guard let self, self.activeRelayBaseURL == base else { return }
                self.relayNodes = nodes
            } catch {
                self?.relayNodesError = error.localizedDescription
            }
            self?.loadingRelayNodes = false
        }
    }

    /// A relay lists the servers tunnelled through it (`/_fugue/nodes`); a relay started with
    /// `--auth-token` only with that token. The server's own relay token is used.
    nonisolated public static func fetchRelayNodesOverHTTP(base: String, token: String) async throws -> [RelayNodeDTO] {
        let clean = base.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: clean + "/_fugue/nodes") else { throw ServerSettingsError.badReply("/_fugue/nodes") }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        // A relay on this Mac or the local network is asked directly, not through the system's proxy.
        if let host = url.host?.lowercased(), RelayAddress.isDirectLANHost(host) { configuration.connectionProxyDictionary = [:] }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 || status == 403 {
            throw ServerSettingsError.server(SL("The relay refused the access token, so it does not list its machines. Check Relay access token above."))
        }
        guard (200..<300).contains(status) else {
            throw ServerSettingsError.server(SL(format: "The relay answered HTTP %d instead of its machine list.", status))
        }
        struct Reply: Decodable { var nodes: [RelayNodeDTO] }
        return try JSONDecoder().decode(Reply.self, from: data).nodes
    }

    // MARK: System permissions

    /// Reads `server.permissions` again (the user switches permissions on in System Settings,
    /// which the server hears nothing of: the settings read it again while they are shown).
    public func reloadPermissions() async {
        guard connection == .connected, supports(ServerSettingsFeature.permissions) else { return }
        if let reply = try? await decode(ServerPermissionsDTO.self, "server.permissions", timeout: 5), reply != permissions {
            permissions = reply
        }
    }

    /// `server.permissions.request {kind}`: macOS' prompt where there is one and the System
    /// Settings pane, on the server's Mac. A server with `permissions.helper.v1` has its menu bar
    /// helper prompt (macOS shows a background process none and does not list it). An older
    /// server on this Mac would prompt itself in vain: this Mac's helper is asked here instead,
    /// and the server only opens the pane. False when the server refused.
    @discardableResult
    public func requestPermission(_ kind: ServerPermissionKind) async -> Bool {
        guard supports(ServerSettingsFeature.permissions) else { return false }
        requestingPermission = kind
        defer { requestingPermission = nil }
        if kind.hasPrompt, transport.isLocal, !supports(ServerSettingsFeature.permissionsHelper),
           permissions?.status(kind) != .granted {
            _ = options.askLocalHelper(.init(kind: kind, openSettings: false))
        }
        do {
            _ = try await decode(ServerPermissionRequestDTO.self, "server.permissions.request", ["kind": kind.rawValue], timeout: 10)
            if errors[.server] != nil { errors[.server] = nil }
            await reloadPermissions()
            return true
        } catch {
            errors[.server] = error.localizedDescription
            return false
        }
    }

    // MARK: Stopping the server

    /// What stopping the server would interrupt (`server.busy_terminals`); nil from a server
    /// without it.
    public func busyTerminals() async -> [BusyTerminalDTO]? {
        guard supports(ServerSettingsFeature.busyTerminals) else { return nil }
        struct Reply: Decodable { var terminals: [BusyTerminalDTO] }
        return try? await decode(Reply.self, "server.busy_terminals", timeout: 2).terminals
    }

    /// `server.shutdown`.
    public func shutdownServer() async throws {
        _ = try await call("server.shutdown", timeout: 4)
    }
}
