import Foundation
import FugueConfigurationValue
import FugueControlProtocol

/// fugue-server answers `fugue feishu send|chats|status` itself (`feishu_send.v1`): over its
/// control socket for the CLI in its terminals, and through `feishu.cli` for the requests this
/// app's own control socket receives. With an older server (or none) the app's
/// `FeishuProactiveSendService` answers as before.
let serverFeishuSendFeature = "feishu_send.v1"

extension FugueServerClient {
    /// Whether this server answers `fugue feishu send|chats|status` (`feishu_send.v1`).
    var supportsFeishuSend: Bool { features?.contains(serverFeishuSendFeature) == true }

    /// `feishu.cli`: the server's reply as the local control reply, or its refusal as the
    /// `LocalControlFailure` the app would have thrown (code and details kept).
    func feishuCLI(subcommand: String, args: [String: ConfigurationValue], blockID: String?, timeout: TimeInterval = 120) throws -> [String: Any] {
        var params: [String: Any] = [
            "subcommand": subcommand,
            "args": args.mapValues(\.jsonObjectValue),
        ]
        if let blockID { params["block_id"] = blockID }
        let raw = try callRaw(method: "feishu.cli", params: params, timeout: timeout)
        let object = (try JSONSerialization.jsonObject(with: raw) as? [String: Any]) ?? [:]
        if let failure = object["failure"] as? [String: Any] {
            throw Self.localControlFailure(fromServerFailure: failure)
        }
        return object["reply"] as? [String: Any] ?? [:]
    }

    static func localControlFailure(fromServerFailure failure: [String: Any]) -> LocalControlFailure {
        let message = failure["message"] as? String ?? "Feishu request failed"
        let code = (failure["code"] as? String).flatMap(ControlErrorCode.init(rawValue:)) ?? .internalError
        var details: [String: ConfigurationValue]?
        if let raw = failure["details"] as? [String: Any], !raw.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: raw) {
            details = try? JSONDecoder().decode([String: ConfigurationValue].self, from: data)
        }
        return LocalControlFailure(message, code: code, details: details)
    }
}
