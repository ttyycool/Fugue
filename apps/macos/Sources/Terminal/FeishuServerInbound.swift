import Foundation

/// How the app takes an inbound Feishu event fugue-server offers it and answers a card action:
/// the server connection in the app, a fake in tests.
protocol FeishuServerInboundChannel: AnyObject, Sendable {
    /// Takes event `id`. True when the app is now its only handler; false when the server no
    /// longer offers it (it handled the event itself, or the connection is gone).
    func claimInbound(id: String) async -> Bool
    /// Answers the card action `id` the app claimed with its callback response (a JSON object),
    /// or nil for none. An answer later than Feishu allows is dropped by the server.
    func answerInbound(id: String, responseJSON: Data?) async
}

extension FugueServerClient: FeishuServerInboundChannel {
    /// Claims and answers run one at a time, in the order the events arrived.
    private static let feishuInboundQueue = DispatchQueue(label: "fugue.server.feishu-inbound", qos: .userInitiated)

    func claimInbound(id: String) async -> Bool {
        await withCheckedContinuation { continuation in
            Self.feishuInboundQueue.async {
                do {
                    try self.feishuClaimInbound(id: id)
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
    }

    func answerInbound(id: String, responseJSON: Data?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.feishuInboundQueue.async {
                let response = responseJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                do {
                    try self.feishuAnswerInbound(id: id, response: response)
                } catch {
                    FeishuBridgeLogger.transport.notice("fugue-server took no answer for Feishu event \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                continuation.resume()
            }
        }
    }
}
