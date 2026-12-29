import Foundation

/// `feishu.groups.*`: the flat groups fugue-server binds to one terminal each
/// (`feishu_groups.v1`). The server also answers `/bind`, `/unbind`, `/primary`, `/share` and
/// quoted messages itself; the Terminal app's tab menu binds and releases groups through these.
let serverFeishuGroupsFeature = "feishu_groups.v1"

/// A flat group bound to one of the server's terminals.
struct ServerFeishuGroupBindingDTO: Codable, Equatable, Sendable {
    var chat_id: String
    var chat_name: String?
    var block_id: String
    var bound_at_ms: Int64? = nil
}

extension FugueServerClient {
    /// Whether this server runs flat groups, sharing and the mention rules (`feishu_groups.v1`).
    var supportsFeishuGroups: Bool { features?.contains(serverFeishuGroupsFeature) == true }

    private func groupsCall(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let raw = try callRaw(method: method, params: params, timeout: 20)
        return (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
    }

    /// Binds `chatID` to the terminal `blockID` (its live topic moves into the group).
    func feishuGroupsBind(chatID: String, chatName: String, blockID: String) throws {
        _ = try groupsCall("feishu.groups.bind", ["chat_id": chatID, "chat_name": chatName, "block_id": blockID])
    }

    /// Creates a group named after the terminal, with the owner in it, and binds it.
    func feishuGroupsCreateAndBind(blockID: String) throws {
        _ = try groupsCall("feishu.groups.create_and_bind", ["block_id": blockID])
    }

    /// Releases the group's terminal (it keeps running) and tells the group.
    func feishuGroupsUnbind(chatID: String) throws {
        _ = try groupsCall("feishu.groups.unbind", ["chat_id": chatID])
    }
}
