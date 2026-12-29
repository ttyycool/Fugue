import Foundation

/// One server-level settings change announced by fugue-server (`settings_events.v1`): event
/// `settings.changed {area, revision}`, sent to every client whoever made the change (this app,
/// Fugue Agents, the menu-bar helper, the Windows tray, a Feishu command). A client reads the area
/// again with the read RPC it already uses (`server.get_config`, `feishu.get_config`, …).
struct ServerSettingsChange: Equatable, Sendable {
    /// `server`, `relay`, `webshell`, `feishu`, `feishu_schedules`, `feishu_grants`,
    /// `feishu_routes`, `agent_integrations` or `remote_hosts`.
    var area: String
    var revision: UInt64

    static let server = "server"
    static let relay = "relay"
    static let webShell = "webshell"
    static let feishu = "feishu"
    static let feishuSchedules = "feishu_schedules"
    static let feishuGrants = "feishu_grants"
    static let feishuRoutes = "feishu_routes"
    static let agentIntegrations = "agent_integrations"
    static let remoteHosts = "remote_hosts"

    /// The change in a `settings.changed` event frame's JSON; nil for any other frame.
    static func decode(eventFrame payload: Data) -> ServerSettingsChange? {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              object["event"] as? String == FugueServerClient.settingsChangedEvent,
              let body = object["payload"] as? [String: Any],
              let area = body["area"] as? String, !area.isEmpty else { return nil }
        let revision = (body["revision"] as? NSNumber)?.uint64Value ?? 0
        return ServerSettingsChange(area: area, revision: revision)
    }
}

extension FugueServerClient {
    static let settingsEventsFeature = "settings_events.v1"
    static let settingsChangedEvent = "settings.changed"

    /// Whether the server announces every settings change (`settings.changed`) and keeps the one
    /// copy of the server-level settings that every client shows: this app hands over its own
    /// copies only while the server has none, and otherwise takes the server's.
    var supportsSettingsEvents: Bool {
        features?.contains(Self.settingsEventsFeature) == true
    }

    /// `handler` gets each `settings.changed` on the main queue. Remove it with
    /// `removeEventHandler`.
    @discardableResult
    func addSettingsChangedHandler(_ handler: @escaping @MainActor (ServerSettingsChange) -> Void) -> UUID {
        addEventHandler { event, payload in
            guard event.event == Self.settingsChangedEvent,
                  let change = ServerSettingsChange.decode(eventFrame: payload) else { return }
            MainActor.assumeIsolated { handler(change) }
        }
    }

    /// `feishu.get_config` as the server sends it (`saved` included, fields this app's DTO does
    /// not know kept).
    func feishuGetConfigObject() throws -> [String: Any] {
        let raw = try callRaw(method: "feishu.get_config", timeout: 10)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }

    /// `feishu.update_config {patch}` (`feishu_config_patch.v1`): the server merges the fields
    /// changed here into the settings it has now, so nothing another client changed meanwhile is
    /// written back stale.
    @discardableResult
    func feishuUpdateConfig(patch: [String: Any]) throws -> ServerFeishuStatusDTO {
        try callDecodable(ServerFeishuStatusDTO.self, method: "feishu.update_config", params: ["patch": patch], timeout: 10)
    }

    var supportsFeishuConfigPatch: Bool { features?.contains("feishu_config_patch.v1") == true }

    /// `feishu.set_config` with a settings object as `feishuGetConfigObject` returns it.
    @discardableResult
    func feishuSetConfigObject(_ config: [String: Any]) throws -> ServerFeishuStatusDTO {
        var params = config
        params.removeValue(forKey: "saved")
        return try callDecodable(ServerFeishuStatusDTO.self, method: "feishu.set_config", params: params, timeout: 10)
    }
}

/// Forwards the `settings.changed` events of this app's fugue-server (`FugueServerRuntime.shared`)
/// as `didChangeNotification` (object: the client; `userInfo`: `area`, `revision`), so each
/// settings model follows the server without holding the connection itself.
@MainActor
final class FugueServerSettingsEvents {
    nonisolated static let didChangeNotification = Notification.Name("FugueServerSettingsDidChange")
    static let shared = FugueServerSettingsEvents()

    private weak var client: FugueServerClient?
    private var token: UUID?
    private var connectObserver: NSObjectProtocol?

    /// `start()` from any thread.
    nonisolated static func ensureStarted() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { shared.start() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { shared.start() } }
        }
    }

    /// Follows the runtime's server from now on (idempotent).
    func start() {
        if connectObserver == nil {
            connectObserver = NotificationCenter.default.addObserver(
                forName: FugueServerRuntime.didConnectNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { FugueServerSettingsEvents.shared.attach(FugueServerRuntime.shared) }
            }
        }
        attach(FugueServerRuntime.shared)
    }

    func attach(_ next: FugueServerClient?) {
        guard next !== client || (next != nil && token == nil) else { return }
        if let token, let client { client.removeEventHandler(token) }
        token = nil
        client = next
        guard let next else { return }
        token = next.addSettingsChangedHandler { [weak next] change in
            guard let next else { return }
            NotificationCenter.default.post(
                name: Self.didChangeNotification,
                object: next,
                userInfo: ["area": change.area, "revision": change.revision]
            )
        }
    }

    /// The change a `didChangeNotification` carries.
    nonisolated static func change(in note: Notification) -> ServerSettingsChange? {
        guard let area = note.userInfo?["area"] as? String else { return nil }
        return ServerSettingsChange(area: area, revision: (note.userInfo?["revision"] as? UInt64) ?? 0)
    }
}
