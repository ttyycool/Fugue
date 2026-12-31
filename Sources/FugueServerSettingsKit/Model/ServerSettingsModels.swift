import Foundation

// The server's answers, as the settings read them. Every field is optional or defaulted, so a
// newer or older server's answer still decodes.

/// `server.info`.
public struct ServerInfoDTO: Decodable, Equatable, Sendable {
    public var version: String?
    public var server_pid: Int?
    public var uptime_seconds: Int?
    public var state_dir: String?
    public var runtime_dir: String?
    public var server_socket: String?
    public var http_base_url: String?
    public var mobile_url: String?
    public var session_count: Int?
    public var window_count: Int?
    public var block_count: Int?
    public var features: [String]?
    public var feishu_enabled: Bool?
    public var feishu_state: String?
    public var feishu_bot_name: String?
    public var relay_state: String?
    public var mobile_pairing: ServerConfigReplyDTO.Pairing?
    /// What build the running server is (`build_identity.v1`, see `ServerBuildIdentity`).
    public var build: String?
    public var revision: String?
    public var executable: String?
    /// When the running server started (servers with `pty_holders.v1`): a server that restarted
    /// itself (`server.restart {relaunch: true}`) may keep its pid but not this.
    public var started_at_ms: Int64?
    /// Its PTY holders (`pty_holders.v1`); nil from a server without them.
    public var pty_holders: ServerPtyHoldersDTO?

    public init(version: String? = nil, server_pid: Int? = nil, uptime_seconds: Int? = nil, state_dir: String? = nil,
                runtime_dir: String? = nil, server_socket: String? = nil, http_base_url: String? = nil, mobile_url: String? = nil,
                session_count: Int? = nil, window_count: Int? = nil, block_count: Int? = nil, features: [String]? = nil,
                feishu_enabled: Bool? = nil, feishu_state: String? = nil, feishu_bot_name: String? = nil,
                relay_state: String? = nil, mobile_pairing: ServerConfigReplyDTO.Pairing? = nil,
                build: String? = nil, revision: String? = nil, executable: String? = nil,
                started_at_ms: Int64? = nil, pty_holders: ServerPtyHoldersDTO? = nil) {
        self.version = version
        self.server_pid = server_pid
        self.uptime_seconds = uptime_seconds
        self.state_dir = state_dir
        self.runtime_dir = runtime_dir
        self.server_socket = server_socket
        self.http_base_url = http_base_url
        self.mobile_url = mobile_url
        self.session_count = session_count
        self.window_count = window_count
        self.block_count = block_count
        self.features = features
        self.feishu_enabled = feishu_enabled
        self.feishu_state = feishu_state
        self.feishu_bot_name = feishu_bot_name
        self.relay_state = relay_state
        self.mobile_pairing = mobile_pairing
        self.build = build
        self.revision = revision
        self.executable = executable
        self.started_at_ms = started_at_ms
        self.pty_holders = pty_holders
    }
}

/// `server.get_config` / `server.set_config`.
public struct ServerConfigReplyDTO: Decodable, Equatable, Sendable {
    public struct Config: Decodable, Equatable, Sendable {
        public var http_port: Int = 17777
        public var allow_lan: Bool = true
        public var auth_token: String = ""
        public var relay_enabled: Bool = false
        public var relay_url: String = ""
        public var relay_auth_token: String = ""
        public var tunnel_id: String = ""
        public var node_name: String = ""

        public init() {}

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            http_port = (try? c.decode(Int.self, forKey: .http_port)) ?? 17777
            allow_lan = (try? c.decode(Bool.self, forKey: .allow_lan)) ?? true
            auth_token = (try? c.decode(String.self, forKey: .auth_token)) ?? ""
            relay_enabled = (try? c.decode(Bool.self, forKey: .relay_enabled)) ?? false
            relay_url = (try? c.decode(String.self, forKey: .relay_url)) ?? ""
            relay_auth_token = (try? c.decode(String.self, forKey: .relay_auth_token)) ?? ""
            tunnel_id = (try? c.decode(String.self, forKey: .tunnel_id)) ?? ""
            node_name = (try? c.decode(String.self, forKey: .node_name)) ?? ""
        }

        enum CodingKeys: String, CodingKey {
            case http_port, allow_lan, auth_token, relay_enabled, relay_url, relay_auth_token, tunnel_id, node_name
        }
    }

    public struct HTTP: Decodable, Equatable, Sendable {
        public var listening: String?
        public var base_url: String?
        public var error: String?
    }

    public struct Pairing: Decodable, Equatable, Sendable {
        public var url: String?
        public var via: String?
        public var reason: String?
        public var relay_state: String?

        public init(url: String? = nil, via: String? = nil, reason: String? = nil, relay_state: String? = nil) {
            self.url = url
            self.via = via
            self.reason = reason
            self.relay_state = relay_state
        }
    }

    public struct Relay: Decodable, Equatable, Sendable {
        public var state: String?
        public var public_url: String?
        public var tunnel_id: String?
        public var error: String?
    }

    public var config: Config
    public var effective: Config?
    public var overridden: [String]?
    public var path: String?
    public var exposed_remotely: Bool?
    public var http: HTTP?
    public var mobile_url: String?
    public var mobile_pairing: Pairing?
    public var relay: Relay?

    /// What is in force: the saved settings with the command line's overrides.
    public var inForce: Config { effective ?? config }
    public func isOverridden(_ field: String) -> Bool { overridden?.contains(field) ?? false }
}

/// `webshell.status`.
public struct WebShellStatusDTO: Decodable, Equatable, Sendable {
    public var enabled: Bool = false
    public var has_token: Bool?
    public var url: String?
    public var display_url: String?
    /// `relay`, `lan`, `loopback` or `none`.
    public var via: String?
    public var relay_state: String?
    public var relay_public_url: String?
    public var active_sessions: Int?
}

/// `feishu.status` (the parts the settings show).
public struct FeishuStatusDTO: Decodable, Equatable, Sendable {
    public var enabled: Bool = false
    public var connection_state: String = ""
    public var bot_name: String?
    public var bot_open_id: String?
    public var last_error: String?
    public var schedule_revision: UInt64?
    public var grants_revision: UInt64?
    public var user_oauth_revision: UInt64?
    public var personal_trigger_revision: UInt64?
    public var owner_open_id: String?
    public var receive_id: String?
    public var receive_id_type: String?
}

/// `feishu.get_config`, kept as the JSON object the server sent: `feishu.set_config` replaces
/// the whole configuration, so a change sends it back with only the edited fields changed and
/// every field this kit does not know kept.
public struct FeishuConfigDocument: Equatable, @unchecked Sendable {
    public var raw: [String: Any]

    public init(raw: [String: Any]) { self.raw = raw }

    public static func == (lhs: FeishuConfigDocument, rhs: FeishuConfigDocument) -> Bool {
        NSDictionary(dictionary: lhs.raw).isEqual(to: rhs.raw)
    }

    func string(_ key: String) -> String { (raw[key] as? String) ?? "" }
    func bool(_ key: String, default value: Bool) -> Bool { (raw[key] as? Bool) ?? value }

    public var enabled: Bool { bool("enabled", default: false) }
    /// `feishu` or `lark`.
    public var domain: String { string("domain").isEmpty ? "feishu" : string("domain") }
    public var appID: String { string("app_id") }
    public var appSecret: String { string("app_secret") }
    public var receiveID: String { string("receive_id") }
    public var receiveIDType: String { string("receive_id_type").isEmpty ? "chat_id" : string("receive_id_type") }
    public var ownerOpenID: String { string("owner_open_id") }
    public var showThinking: Bool { bool("show_thinking", default: true) }
    public var showTools: Bool { bool("show_tools", default: true) }
    public var hasCredentials: Bool {
        !appID.trimmingCharacters(in: .whitespaces).isEmpty && !appSecret.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// `bridge` (`BridgeSettings`, snake_case): launcher and group preferences.
    public var bridge: [String: Any] { (raw["bridge"] as? [String: Any]) ?? [:] }
    /// `schedule` (`ScheduleSettings`).
    public var schedule: [String: Any] { (raw["schedule"] as? [String: Any]) ?? [:] }

    public var defaultLauncherAgent: String { (bridge["default_launcher_agent"] as? String) ?? "codex" }
    public func bridgeBool(_ key: String, default value: Bool) -> Bool { (bridge[key] as? Bool) ?? value }
    public var groupLayoutFlat: Bool { (bridge["group_session_layout"] as? String) == "flat" }

    /// `patch` merged into `current` as the server's `feishu.update_config` does: top-level fields
    /// replace, `bridge` and `schedule` merge key by key (null removes a key); `saved` and the
    /// relay fields (the server's own setting) are left out.
    public static func merging(_ patch: [String: Any], into current: [String: Any]) -> [String: Any] {
        var out = current
        out.removeValue(forKey: "saved")
        for (key, value) in patch where key != "saved" && !key.hasPrefix("web_terminal_relay_") {
            if key == "bridge" || key == "schedule", let fields = value as? [String: Any] {
                var section = (current[key] as? [String: Any]) ?? [:]
                for (field, fieldValue) in fields {
                    if fieldValue is NSNull { section.removeValue(forKey: field) } else { section[field] = fieldValue }
                }
                out[key] = section
            } else {
                out[key] = value
            }
        }
        return out
    }

    /// The document to send with `feishu.set_config`: the relay fields of older apps cleared (an
    /// empty relay host leaves the server's relay alone; it is the server's own setting).
    public func forSending() -> [String: Any] {
        var out = raw
        out["web_terminal_relay_enabled"] = false
        out["web_terminal_relay_host"] = ""
        return out
    }
}

/// `agent.integrations.status`.
public struct AgentIntegrationReportDTO: Decodable, Equatable, Sendable {
    public struct Item: Decodable, Equatable, Sendable {
        public var kind: String
        public var path: String?
        public var state: String
    }

    public struct Harness: Decodable, Equatable, Sendable, Identifiable {
        public var id: String
        public var detected: Bool
        public var items: [Item]
        public var session_naming: Bool?
    }

    public struct Step: Decodable, Equatable, Sendable {
        public var harnesses: [String]?
        public var kind: String?
        public var path: String?
        public var change: String?
        /// Why it was left, for a window that words it itself; nil from an older server.
        public var problem: String?
    }

    public var scope: String?
    public var harnesses: [Harness] = []
    public var steps: [Step]?

    /// Installed for some agent (current or outdated), as the Terminal's switch reads it. A status
    /// line alone (`fugue hooks setup`) is not the integration.
    public var enabled: Bool { harnesses.contains { $0.items.contains { $0.kind != "status_line" && ["current", "outdated"].contains($0.state) } } }
    public var sessionNaming: Bool { harnesses.contains { $0.session_naming == true } }
    public var needsUpdate: Bool {
        enabled && harnesses.filter(\.detected).contains { $0.items.contains { ["missing", "outdated"].contains($0.state) } }
    }
    /// The files an install or removal had to leave as they were (someone else's, or not to be read
    /// or written) and why, a line for each; empty when there were none.
    @MainActor public var conflicts: String {
        let left = (steps ?? []).filter { ["foreign", "unreadable", "failed"].contains($0.change ?? "") }
        guard !left.isEmpty else { return "" }
        let chinese = ServerSettingsLocalization.language == .simplifiedChinese
        // An agent's hooks and status line can be in one file, which is said once.
        let files = left.map { $0.path ?? "" }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        let lines = files.map { file -> String in
            let steps = left.filter { ($0.path ?? "") == file }
            func list(_ words: [String]) -> String {
                words.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.joined(separator: chinese ? "、" : ", ")
            }
            let agents = list(steps.flatMap { $0.harnesses ?? [] }.map(AgentsPage.agentName))
            let kinds = list(steps.compactMap(\.kind).map { SL($0.replacingOccurrences(of: "_", with: " ")) })
            return SL(format: "%1$@ (%2$@): %3$@", agents, kinds, Self.why(steps[0], file))
        }
        return ([SL("These were left as they were. Everything else is done.")] + lines).joined(separator: "\n")
    }

    private static func why(_ step: Step, _ file: String) -> String {
        switch (step.change, step.problem) {
        case ("foreign", _): return SL(format: "%@ already has a skill named fugue that Fugue did not install", file)
        case (_, "link"): return SL(format: "%@ is a link or is reached through one, and Fugue does not write through links", file)
        case (_, "format"): return SL(format: "%@ is not in the format the agent uses. Correct it, then try again", file)
        case (_, "changed"): return SL(format: "%@ was changed by something else just now. Try again", file)
        default: return SL(format: "%@ could not be read or written. Check its permissions", file)
        }
    }
}

/// One saved remote host (`remote_hosts.list`).
public struct RemoteHostDTO: Decodable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var address: String
    /// `http`, `https`, `ssh` or `unixSocket`.
    public var kind: String
    public var relay_tunnel_id: String?
    public var cli_name: String?
    public var has_token: Bool?
    /// Only on this Mac's socket.
    public var token: String?
    public var allow_peer_control: Bool = false

    public var isRelayed: Bool { relay_tunnel_id != nil || address.contains("/t/") }
}

/// A relay's machine list (`/_fugue/nodes`).
public struct RelayNodeDTO: Decodable, Equatable, Sendable, Identifiable {
    public var tunnelId: String
    public var name: String
    public var os: String
    public var arch: String?
    public var serverVersion: String?
    public var relayPath: String
    public var directUrls: [String] = []
    public var authRequired: Bool = true
    public var capabilities: [String]?
    public var connectedAt: Int?

    public var id: String { tunnelId }

    public func relayConnectURL(relayBaseURL: String) -> String {
        let base = relayBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let path = relayPath.hasPrefix("/") ? relayPath : "/\(relayPath)"
        return base + path
    }

    public var osSymbol: String {
        switch os.lowercased() {
        case "windows": return "pc"
        case "macos", "darwin": return "laptopcomputer"
        case "linux": return "server.rack"
        default: return "desktopcomputer"
        }
    }

    public var prettyOS: String {
        switch os.lowercased() {
        case "windows": return "Windows"
        case "macos", "darwin": return "macOS"
        case "linux": return "Linux"
        default: return os.capitalized
        }
    }

    /// The saved host that already reaches this machine: through the relay at `relayBaseURL`,
    /// through any relay's tunnel of the same id, or at one of its direct URLs. Addresses are
    /// compared as they are saved (normalized, whatever their case).
    public func savedHost(relayBaseURL: String, among hosts: [RemoteHostDTO]) -> RemoteHostDTO? {
        func normalized(_ raw: String) -> String {
            if case .success(let parsed) = RemoteHostAddress.parse(raw) { return parsed.normalized.lowercased() }
            return raw.lowercased()
        }
        let relayAddress = normalized(relayConnectURL(relayBaseURL: relayBaseURL))
        let direct = Set(directUrls.map(normalized))
        let tunnelPath = "/t/" + tunnelId.lowercased()
        return hosts.first { host in
            let address = normalized(host.address)
            return address == relayAddress || direct.contains(address) || address.hasSuffix(tunnelPath)
        }
    }

    /// The fugue-servers among a relay's tunnels, without `ownTunnelID`.
    public static func servers(_ nodes: [RelayNodeDTO], ownTunnelID: String?) -> [RelayNodeDTO] {
        let own = ownTunnelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return nodes.filter { node in
            if !own.isEmpty, node.tunnelId == own { return false }
            if let capabilities = node.capabilities, !capabilities.isEmpty { return capabilities.contains("server") }
            return node.os.lowercased() != "unknown"
        }
    }
}

/// `feishu.schedule.state`.
public struct ScheduleStateDTO: Decodable, Equatable, Sendable {
    public var revision: UInt64?
    public var tasks: [ScheduledTaskDTO] = []
    public var keep_alive: Bool?
}

/// One scheduled task (the server's `ScheduledTask`, camelCase as the app wrote it).
public struct ScheduledTaskDTO: Decodable, Equatable, Sendable, Identifiable {
    /// When a task fires. JSON as the server keeps it, one key naming the kind:
    /// `{"cron":{"expression":"0 9 * * 1-5","timeZoneID":"Asia/Shanghai"}}`,
    /// `{"interval":{"minutes":30}}`, `{"once":{"at":"2026-12-10T01:00:00Z"}}`.
    public struct Trigger: Decodable, Equatable, Sendable {
        /// `cron`, `interval` or `once`.
        public var type: String
        public var expression: String?
        public var timeZoneID: String?
        public var minutes: Int?
        public var at: String?

        public init(type: String, expression: String? = nil, timeZoneID: String? = nil, minutes: Int? = nil, at: String? = nil) {
            self.type = type
            self.expression = expression
            self.timeZoneID = timeZoneID
            self.minutes = minutes
            self.at = at
        }

        private struct Key: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        private struct Body: Decodable {
            var expression: String?
            var timeZoneID: String?
            var minutes: Int?
            var at: String?
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: Key.self)
            guard let key = container.allKeys.first else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "empty trigger"))
            }
            let body = (try? container.decode(Body.self, forKey: key)) ?? Body()
            self.init(type: key.stringValue, expression: body.expression, timeZoneID: body.timeZoneID,
                      minutes: body.minutes, at: body.at)
        }

        public var json: [String: Any] {
            var body: [String: Any] = [:]
            if let expression { body["expression"] = expression }
            if let timeZoneID, !timeZoneID.isEmpty { body["timeZoneID"] = timeZoneID }
            if let minutes { body["minutes"] = minutes }
            if let at { body["at"] = at }
            return [type: body]
        }
    }

    public struct Precondition: Decodable, Equatable, Sendable {
        public var script: String
        public var enabled: Bool?
    }

    public struct Stats: Decodable, Equatable, Sendable {
        public var dispatched: Int?
        public var completed: Int?
        public var failed: Int?
        public var skipped: Int?
        public var missed: Int?
        public var consecutiveFailures: Int?
    }

    public var id: String
    public var name: String
    /// `active`, `paused` or `completed`.
    public var state: String
    public var trigger: Trigger
    public var agent: String
    public var model: String?
    public var effort: String?
    public var workingDirectory: String
    public var prompt: String
    /// `inherit`, `direct` or a group's `oc_…`.
    public var target: String
    /// `launchAgent` or `notifyOnly`.
    public var deliveryMode: String
    public var silent: Bool = false
    /// A work calendar the task follows (`cn`), and which days it runs on (`workday`/`restday`).
    public var calendarID: String?
    public var calendarDayType: String?
    public var titleTemplate: String?
    /// A Bash script deciding whether a run goes ahead (it runs only when the script prints 1).
    public var precondition: Precondition?
    public var missedAlert: Bool?
    /// Idle tab auto-close override in hours (nil: the default, 0: never).
    public var tabIdleCloseHours: Double?
    public var lastRunAt: String?
    public var lastRunOutcome: String?
    public var nextRunAt: String?
    public var stats: Stats?
}

/// A work calendar a scheduled task can follow (`schedule.calendars` through
/// `feishu.schedule.cli`).
public struct WorkCalendarDTO: Equatable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var error: String?
    /// What today is in this calendar: `working`, `rest`, `error` (with `todayReason`) or
    /// `bypassed`, and the date it was checked for.
    public var todayStatus: String?
    public var todayReason: String?
    public var todayDate: String?

    public init(id: String, label: String, error: String? = nil, todayStatus: String? = nil, todayReason: String? = nil,
                todayDate: String? = nil) {
        self.id = id
        self.label = label
        self.error = error
        self.todayStatus = todayStatus
        self.todayReason = todayReason
        self.todayDate = todayDate
    }
}

/// The China work calendar's automatic update, as `schedule.calendars` reports it.
public struct WorkCalendarAutoUpdateDTO: Equatable, Sendable {
    public var enabled: Bool
    /// `up_to_date`, `updated`, `not_published`, `failed`, `never_checked`, `disabled`, …
    public var outcome: String
    public var detail: String
    public var lastCheckedAt: String?
    public var coverageEnd: String?
    /// The years the last check brought in, and the ones not published yet.
    public var updatedYears: [Int]
    public var pendingYears: [Int]

    public init(raw: [String: Any]) {
        enabled = raw["enabled"] as? Bool ?? false
        outcome = raw["outcome"] as? String ?? ""
        detail = raw["detail"] as? String ?? ""
        lastCheckedAt = raw["last_checked_at"] as? String
        coverageEnd = raw["coverage_end"] as? String
        updatedYears = (raw["updated_years"] as? [NSNumber] ?? []).map(\.intValue)
        pendingYears = (raw["pending_years"] as? [NSNumber] ?? []).map(\.intValue)
    }

    public var isError: Bool { ["failed", "validation_failed", "validationFailed"].contains(outcome) }

    /// `detail` when it says more than the summary line under the switch does (an error, the
    /// years brought in or still unpublished, a notice such as an expiry reminder); nil when it
    /// only repeats the coverage date or that updates are off. The Terminal's
    /// `calendarAutoUpdateDetailToDisplay`.
    public var detailToDisplay: String? {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isError || !updatedYears.isEmpty || !pendingYears.isEmpty { return trimmed }
        switch outcome {
        case "updated", "not_published", "notPublished":
            return trimmed
        case "disabled":
            return Self.saysOnlyDisabled(trimmed) || Self.saysOnlyCoverage(trimmed, coverageEnd: coverageEnd) ? nil : trimmed
        default:
            return Self.saysOnlyCoverage(trimmed, coverageEnd: coverageEnd) ? nil : trimmed
        }
    }

    private static let sentenceEnds = CharacterSet(charactersIn: ".。 ")

    static func saysOnlyCoverage(_ detail: String, coverageEnd: String?) -> Bool {
        let normalized = detail.trimmingCharacters(in: sentenceEnds)
        let end = coverageEnd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        for prefix in ["CN work calendar already covers through ", "Coverage through ", "中国法定工作日历已覆盖至 ", "已覆盖至 ", "覆盖至 "]
        where normalized.hasPrefix(prefix) {
            let rest = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if (!end.isEmpty && rest == end) || isISODate(rest) { return true }
        }
        return false
    }

    static func saysOnlyDisabled(_ detail: String) -> Bool {
        ["Automatic work calendar updates are disabled", "工作日历自动更新已关闭",
         SL("Automatic work calendar updates are disabled.").trimmingCharacters(in: sentenceEnds)]
            .contains(detail.trimmingCharacters(in: sentenceEnds))
    }

    /// `2026-12-31`, a day that exists.
    static func isISODate(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard value.count == 10, bytes.count == 10, bytes[4] == 45, bytes[7] == 45,
              let year = Int(value.prefix(4)), let month = Int(value.dropFirst(5).prefix(2)), let day = Int(value.dropFirst(8).prefix(2)),
              (1...12).contains(month), (1...31).contains(day) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return false }
        let back = calendar.dateComponents([.year, .month, .day], from: date)
        return back.year == year && back.month == month && back.day == day
    }
}

/// `server.busy_terminals`.
public struct BusyTerminalDTO: Decodable, Equatable, Sendable {
    public var block_id: String
    public var name: String
    /// `working`, `blocked` or `unseen`.
    public var reason: String
    public var agent: String?
}

/// `feishu.grants.list`'s grants.
public struct FeishuGrantDTO: Decodable, Equatable, Sendable, Identifiable {
    public var id: String
    public var granteeOpenID: String
    public var granteeName: String
    public var scope: String
    public var chatID: String
    public var remainingMessages: Int?
    /// When the grant ends (ISO 8601); nil: until revoked.
    public var expiresAt: String?
}
