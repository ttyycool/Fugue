import Foundation
import FugueConfigurationValue
import FugueControlProtocol

/// `fugue feishu send|chats|status` answered by fugue-server (`feishu_send.v1`).
///
/// The server keeps the topics, the scheduled runs (silent ones included) and the Feishu
/// connection, so it sends a terminal's messages into that terminal's topic, app or no app. This
/// app's control socket forwards the requests it receives (a terminal it hosts locally, or the
/// CLI outside any terminal) with the pane's server block; `fugue feishu title` stays the app's.
extension FeishuBridgeCoordinator {
    /// The connection to a server that answers `fugue feishu send|chats|status`; nil without one.
    var serverSendClient: FugueServerClient? {
        guard let client = FugueServerRuntime.shared, client.isConnected, client.supportsFeishuSend else {
            return nil
        }
        return client
    }

    /// The subcommands the server answers (`send`, `chats`, `status`).
    static func serverAnswersFeishuCLI(_ subcommand: String) -> Bool {
        ["send", "chats", "status", "user_send", "trigger_reply"].contains(subcommand.lowercased())
    }

    /// The server block a `-b`/`FUGUE_PANE` value names: the pane's server block when this app
    /// shows it, else the value itself (a terminal the server hosts names its own block).
    func serverBlockID(forControlBlock rawBlock: String?) -> String? {
        guard let rawBlock, !rawBlock.isEmpty else { return nil }
        let bare = rawBlock.hasPrefix("block:") ? String(rawBlock.dropFirst("block:".count)) : rawBlock
        if let paneID = UUID(uuidString: bare), let (_, blockID) = serverHostedBlock(for: paneID) {
            return blockID
        }
        return rawBlock
    }

    /// Sends the request to the server off the main thread and returns its reply.
    static func forwardFeishuCLI(
        subcommand: String,
        args: [String: ConfigurationValue],
        blockID: String?,
        client: FugueServerClient
    ) async throws -> [String: Any] {
        let result: Result<[String: Any], Error> = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Result {
                    try client.feishuCLI(subcommand: subcommand, args: args, blockID: blockID)
                })
            }
        }
        switch result {
        case .success(let reply):
            return reply
        case .failure(let error as LocalControlFailure):
            throw error
        case .failure(let error):
            throw LocalControlFailure(error.localizedDescription, code: .internalError)
        }
    }
}
