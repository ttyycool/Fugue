import Foundation
import FugueControlProtocol

/// Topic routes kept by fugue-server (`feishu_routes.v1`): where a terminal's Feishu topics open
/// (`feishu.route.*`), each session's default group for new tabs (`feishu.session_route.*`), and
/// what Settings › Integrations › Feishu › Topic Routing shows (`feishu.routes.*`). The server
/// opens the topics, so it owns the routes; this app reads and changes them there. A change made
/// anywhere is announced as `settings.changed` of the area `feishu_routes`.
let serverFeishuRoutesFeature = "feishu_routes.v1"

/// `feishu.routes.get`: every route, flat binding and session default, and the groups a tab may
/// be routed to.
struct ServerFeishuRoutesDTO: Decodable, Equatable, Sendable {
    struct Route: Decodable, Equatable, Sendable {
        var block_id: String
        var session_id: String?
        var chat_id: String
        var chat_name: String?
        var chat_mode: String?
        var routed_at: String?
        /// `bound` once the block's live topic is in the group, `pending` until then.
        var state: String
        var root_message_id: String?
    }

    struct Flat: Decodable, Equatable, Sendable {
        var block_id: String
        var chat_id: String
        var chat_name: String?
    }

    struct SessionDefault: Decodable, Equatable, Sendable {
        var session_id: String
        var chat_id: String
        var chat_name: String?
        var chat_mode: String?
    }

    struct Chat: Decodable, Equatable, Sendable {
        var id: String
        var name: String?
        var chat_mode: String?
        var recent: Bool?
    }

    var configured: Bool = false
    var editable: Bool = false
    var routes: [Route] = []
    var flat: [Flat] = []
    var session_defaults: [SessionDefault] = []
    var chats: [Chat] = []

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = try c.decodeIfPresent(Bool.self, forKey: .configured) ?? false
        editable = try c.decodeIfPresent(Bool.self, forKey: .editable) ?? false
        routes = try c.decodeIfPresent([Route].self, forKey: .routes) ?? []
        flat = try c.decodeIfPresent([Flat].self, forKey: .flat) ?? []
        session_defaults = try c.decodeIfPresent([SessionDefault].self, forKey: .session_defaults) ?? []
        chats = try c.decodeIfPresent([Chat].self, forKey: .chats) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case configured, editable, routes, flat, session_defaults, chats
    }
}

/// `window.new` / `session.create`'s `feishu_route`: where the new tab's Feishu topics open when
/// it should not simply inherit its session's default group.
enum ServerNewTabFeishuRoute: Equatable, Sendable {
    /// The tab does not inherit the session's default group.
    case none
    /// The tab's topics open in this group, set without asking Feishu (a restored tab's route).
    case chat(FeishuGroupDefaultRoute)

    var jsonValue: Any {
        switch self {
        case .none: return "none"
        case .chat(let route): return route.serverJSON
        }
    }
}

extension SessionRestoreSnapshot.Tab {
    /// The route this saved tab's first terminal is opened with on the server: the group the
    /// record names, or none (the session was saved with the server's routes, and the tab had
    /// none). Nil for a session saved without them: the tab inherits its session's default.
    func restoredFeishuRoute(routesRecorded: Bool) -> ServerNewTabFeishuRoute? {
        if let feishuRoute { return .chat(feishuRoute) }
        return routesRecorded ? ServerNewTabFeishuRoute.none : nil
    }
}

extension FeishuGroupDefaultRoute {
    /// `{chat_id, chat_name, chat_mode?}`, as the server's route parameters take a group.
    var serverJSON: [String: Any] {
        var object: [String: Any] = ["chat_id": chatID, "chat_name": displayName]
        if let chatMode, !chatMode.isEmpty { object["chat_mode"] = chatMode }
        return object
    }
}

extension FugueServerClient {
    /// Whether this server keeps the topic routes (`feishu_routes.v1`).
    var supportsFeishuRoutes: Bool { features?.contains(serverFeishuRoutesFeature) == true }

    /// One `feishu.route*` call: the reply object, or the server's refusal as the
    /// `LocalControlFailure` the app would have thrown (code and details kept).
    private func routesCall(_ method: String, _ params: [String: Any] = [:], timeout: TimeInterval = 30) throws -> [String: Any] {
        let raw = try callRaw(method: method, params: params, timeout: timeout)
        let object = (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        if let failure = object["failure"] as? [String: Any] {
            throw Self.localControlFailure(fromServerFailure: failure)
        }
        return object["reply"] as? [String: Any] ?? object
    }

    func feishuRoutesGet() throws -> ServerFeishuRoutesDTO {
        try callDecodable(ServerFeishuRoutesDTO.self, method: "feishu.routes.get", timeout: 10)
    }

    /// Lists the bot's groups again; the groups a tab may be routed to and, when the listing
    /// failed, why.
    func feishuRoutesRefreshChats() throws -> (chats: [ServerFeishuRoutesDTO.Chat], error: String?) {
        let reply = try routesCall("feishu.routes.refresh_chats")
        let data = try JSONSerialization.data(withJSONObject: reply["chats"] as? [Any] ?? [])
        let chats = try JSONDecoder().decode([ServerFeishuRoutesDTO.Chat].self, from: data)
        let error = (reply["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (chats, error)
    }

    /// Whether topics can open in `chatID`: the group as Feishu reports it, or the reason not.
    func feishuRouteCheck(chatID: String) throws -> FeishuChatInfo {
        let reply = try routesCall("feishu.route.check", ["chat_id": chatID])
        let mode = (reply["chat_mode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return FeishuChatInfo(
            chatID: reply["chat_id"] as? String ?? chatID,
            name: reply["chat_name"] as? String ?? "",
            chatMode: mode
        )
    }

    /// Routes `blockID` to `chatID` (its live topic moves there); the block's route status.
    func feishuRouteSet(blockID: String, chatID: String) throws -> [String: Any] {
        try routesCall("feishu.route.set", ["block_id": blockID, "chat_id": chatID])
    }

    func feishuRouteClear(blockID: String) throws -> [String: Any] {
        try routesCall("feishu.route.clear", ["block_id": blockID])
    }

    func feishuRouteStatus(blockID: String, timeout: TimeInterval = 5) throws -> [String: Any] {
        try routesCall("feishu.route.status", ["block_id": blockID], timeout: timeout)
    }

    /// Sets (or, with nil, clears) the default group new tabs of `sessionID` inherit.
    func feishuSessionRouteSet(sessionID: String, route: FeishuGroupDefaultRoute?) throws {
        if let route {
            var params = route.serverJSON
            params["session_id"] = sessionID
            _ = try routesCall("feishu.session_route.set", params, timeout: 10)
        } else {
            _ = try routesCall("feishu.session_route.clear", ["session_id": sessionID], timeout: 10)
        }
    }
}
