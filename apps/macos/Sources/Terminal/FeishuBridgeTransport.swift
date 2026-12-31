import Foundation
import FugueCodingAgents

/// What Feishu reports about a chat the bot can see (`GET /im/v1/chats/:chat_id`).
struct FeishuChatInfo: Equatable, Sendable {
    var chatID: String
    var name: String
    /// `group` (a regular group), `topic` (a topic-only group) or `p2p`; nil when not reported.
    var chatMode: String? = nil
}

// MARK: - Inbound Event Parsing

/// A message to the bot, as far as the owner question needs it (`FeishuOwnerPairing`).
struct FeishuInboundMessage: Equatable, Sendable {
    var eventID: String
    var chatID: String
    var chatType: String
    var senderOpenID: String
    /// The message's text, shown in the question; empty for an image, a file or a card.
    var text: String
}

struct FeishuInboundCardAction: Equatable, Sendable {
    var eventID: String
    var openChatID: String
    var operatorOpenID: String
}

enum FeishuInboundEvent: Equatable, Sendable {
    case message(FeishuInboundMessage)
    case cardAction(FeishuInboundCardAction)

    var eventID: String {
        switch self {
        case .message(let m): return m.eventID
        case .cardAction(let c): return c.eventID
        }
    }
}

/// Reads an event as Feishu delivers it, which fugue-server passes on unchanged.
enum FeishuInboundParser {
    static func parse(payload: Data) -> FeishuInboundEvent? {
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            return nil
        }
        let header = root["header"] as? [String: Any] ?? [:]
        let eventType = (header["event_type"] as? String) ?? (root["type"] as? String) ?? ""
        let eventID = (header["event_id"] as? String) ?? (root["uuid"] as? String) ?? UUID().uuidString
        let event = root["event"] as? [String: Any] ?? root
        switch eventType {
        case "im.message.receive_v1": return parseMessageEvent(eventID: eventID, event: event)
        case "card.action.trigger": return parseCardActionEvent(eventID: eventID, event: event)
        default: return nil
        }
    }

    private static func parseMessageEvent(eventID: String, event: [String: Any]) -> FeishuInboundEvent? {
        guard let message = event["message"] as? [String: Any] else { return nil }
        let sender = event["sender"] as? [String: Any]
        let senderType = (sender?["sender_type"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard senderType.isEmpty || senderType == "user" else { return nil }
        let senderID = sender?["sender_id"] as? [String: Any]
        return .message(FeishuInboundMessage(
            eventID: eventID,
            chatID: (message["chat_id"] as? String) ?? "",
            chatType: (message["chat_type"] as? String) ?? "",
            senderOpenID: (senderID?["open_id"] as? String) ?? "",
            text: messageText((message["content"] as? String) ?? "")
        ))
    }

    private static func parseCardActionEvent(eventID: String, event: [String: Any]) -> FeishuInboundEvent? {
        let context = event["context"] as? [String: Any]
        let op = event["operator"] as? [String: Any]
        return .cardAction(FeishuInboundCardAction(
            eventID: eventID,
            openChatID: (context?["open_chat_id"] as? String) ?? (event["open_chat_id"] as? String) ?? "",
            operatorOpenID: (op?["open_id"] as? String) ?? ""
        ))
    }

    /// The text of a text message or a rich text post (its title and lines), without the
    /// placeholders Feishu puts for mentions.
    static func messageText(_ rawContent: String) -> String {
        guard let data = rawContent.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return "" }
        let text: String
        if let plain = json["text"] as? String {
            text = plain
        } else {
            // A post is the body itself or one body per language.
            let bodies = [json] + json.keys.sorted().compactMap { json[$0] as? [String: Any] }
            guard let body = bodies.first(where: { $0["content"] is [[[String: Any]]] }),
                  let rows = body["content"] as? [[[String: Any]]] else { return "" }
            let title = (body["title"] as? String).map { [$0] } ?? []
            text = (title + rows.map { row in row.compactMap { $0["text"] as? String }.joined() })
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
        return mentionPlaceholderRegex
            .stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let mentionPlaceholderRegex: NSRegularExpression = compileStaticRegex(#"@_user_\d+\s*"#)
}
