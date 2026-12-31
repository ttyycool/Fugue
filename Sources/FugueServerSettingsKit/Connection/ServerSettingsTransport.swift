import Foundation

/// How the server settings views reach one fugue-server: RPCs and the events it broadcasts.
///
/// The kit has its own client (`ServerSettingsSocketClient`, this Mac's socket or a server's
/// `/v1/ws`), which the menu bar helper and Fugue Agents use for this Mac's server; tests answer
/// with canned replies through the same protocol.
public protocol ServerSettingsTransport: AnyObject, Sendable {
    /// Connects, when not connected yet.
    func connect() async throws
    /// One RPC: the bytes of its `result` (`{}` when it has none). Throws the server's error.
    func call(_ method: String, params: [String: Any], timeout: TimeInterval) async throws -> Data
    /// Every event the server broadcasts: its name and the bytes of its `payload` (`{}` when it
    /// has none). Set once, before `connect`.
    func setEventHandler(_ handler: @escaping @Sendable (_ name: String, _ payload: Data) -> Void)
    /// Called when the connection drops.
    func setDisconnectHandler(_ handler: @escaping @Sendable () -> Void)
    /// This machine's server over its local socket: only such a connection is given tokens
    /// (saved hosts', the new bot's secret).
    var isLocal: Bool { get }
    func close()
}

public enum ServerSettingsError: LocalizedError, Equatable {
    case notConnected
    case timedOut(String)
    case server(String)
    case badReply(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected: return SL("Not connected to Fugue Server")
        case .timedOut(let method): return SL(format: "Fugue Server did not answer in time (%@)", method)
        case .server(let message): return message
        case .badReply(let method): return SL(format: "Fugue Server sent an answer this window cannot read (%@)", method)
        case .unsupported(let feature): return SL(format: "This Fugue Server does not offer %@. Update it to change this here.", feature)
        }
    }
}

/// The feature strings the settings read from `server.version`.
public enum ServerSettingsFeature {
    /// E1: `settings.changed {area, revision}` after every server-level settings change.
    public static let settingsEvents = "settings_events.v1"
    public static let remoteHosts = "remote_hosts.v1"
    public static let agentLaunch = "agent_launch.v1"
    /// `agent.commands.*`: the commands the user registered for coding agents.
    public static let agentCommands = "agent_commands.v1"
    public static let busyTerminals = "busy_terminals.v1"
    public static let feishuSchedules = "feishu_schedules.v1"
    public static let feishuRegistration = "feishu_registration.v1"
    public static let feishuGrants = "feishu_grants.v1"
    /// `feishu.update_config {patch}`: the server merges a change into its current settings.
    public static let feishuConfigPatch = "feishu_config_patch.v1"
    /// The Feishu user OAuth hosted by the server (`feishu.cli` `auth`).
    public static let feishuOAuth = "feishu_oauth.v1"
    public static let feishuPersonalTrigger = "feishu_personal_trigger.v1"
    public static let feishuSendAsUser = "feishu_send_as_user.v1"
    public static let feishuSendAsUserFooter = "feishu_send_as_user_footer.v1"
    public static let feishuSendAsUserPlugins = "feishu_send_as_user_plugins.v1"
    /// `feishu.permissions.audit` and the one-scan permission top-up.
    public static let feishuPermissions = "feishu_permissions.v1"
    /// `feishu.card_footer.test`: the card footer script run once on the server's machine.
    public static let feishuCardFooterTest = "feishu_card_footer_test.v1"
    /// The server's web terminal starts coding agents (and honours "skip permission prompts").
    public static let webTerminalAgents = "web_terminal_agents.v1"
    /// `server.permissions` / `server.permissions.request`: the macOS permissions the server's
    /// terminals get, asked of and requested by the server itself.
    public static let permissions = "permissions.v1"
    /// The server has the menu bar helper show macOS' prompts (a background process gets none),
    /// reads the statuses afresh and reports `restart_required`.
    public static let permissionsHelper = "permissions.helper.v1"
}

/// The areas of E1 (`settings.changed`'s `area`).
public enum ServerSettingsArea: String, CaseIterable, Sendable {
    case server, relay, webshell, feishu
    case feishuSchedules = "feishu_schedules"
    case feishuGrants = "feishu_grants"
    case agentIntegrations = "agent_integrations"
    case agentCommands = "agent_commands"
    case remoteHosts = "remote_hosts"
}

/// One E1 event, as the server sends it.
public struct ServerSettingsChange: Equatable, Sendable {
    public var area: ServerSettingsArea
    public var revision: UInt64?

    /// `settings.changed`'s payload; nil when it names no area this kit knows.
    public static func parse(_ payload: Data) -> ServerSettingsChange? {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let raw = object["area"] as? String, let area = ServerSettingsArea(rawValue: raw) else { return nil }
        let revision = (object["revision"] as? NSNumber)?.uint64Value
        return ServerSettingsChange(area: area, revision: revision)
    }
}
