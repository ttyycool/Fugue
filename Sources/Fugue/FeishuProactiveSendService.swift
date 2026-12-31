import Foundation
import FugueConfigurationValue
import FugueControlProtocol

/// `fugue feishu route` and `fugue feishu title` (`LocalControlRouter.handleFeishuAsync`): the
/// commands that name one of this app's tabs. fugue-server does the work; `send`, `chats` and
/// `status` go to it as they are.
@MainActor
enum FeishuProactiveSendService {
    static func handle(
        subcommand: String,
        args: [String: ConfigurationValue],
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        switch subcommand.lowercased() {
        case "title":
            return try await updateTopicTitlePayload(args: args, paneID: paneID, coordinator: coordinator)
        case "route":
            return try await routePayload(args: args, paneID: paneID, coordinator: coordinator)
        default:
            throw LocalControlFailure("Use fugue feishu send|title|route|chats|status", code: .badRequest)
        }
    }

    // MARK: - Route

    /// `fugue feishu route [--chat CHAT_ID | --clear]`: routes the pane's topics to a group, stops
    /// routing it, or (with neither) reports its route and topic.
    private static func routePayload(
        args: [String: ConfigurationValue],
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        guard let paneID else {
            throw LocalControlFailure("No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK", code: .badRequest)
        }
        if case .bool(true)? = args["clear"] {
            return try await coordinator.clearRoute(ofPane: paneID)
        }
        if let rawChat = stringArg(args, "chat_id") {
            let chat = try await coordinator.validatePaneRouteChat(rawChat)
            return try await coordinator.routePane(paneID, to: chat)
        }
        guard coordinator.locatePane(paneID) != nil else {
            throw LocalControlFailure("The terminal is no longer available", code: .notFound)
        }
        return try await coordinator.routeStatus(ofPane: paneID)
    }

    // MARK: - Topic Title

    /// `fugue feishu title TITLE`: names the topic of the pane's agent. The server shortens the title.
    private static func updateTopicTitlePayload(
        args: [String: ConfigurationValue],
        paneID: UUID?,
        coordinator: FeishuBridgeCoordinator
    ) async throws -> [String: Any] {
        guard coordinator.preferences.hasCredentials else {
            throw LocalControlFailure("Feishu bot credentials are not configured", code: .permissionDenied)
        }
        guard let paneID else {
            throw LocalControlFailure("No terminal pane specified; run inside a Fugue terminal or pass -b BLOCK", code: .badRequest)
        }
        let title = (stringArg(args, "title") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            throw LocalControlFailure("Topic title cannot be empty", code: .badRequest)
        }
        guard let reply = try await coordinator.forwardTopicTitleToServer(paneID: paneID, title: title) else {
            throw LocalControlFailure(
                "This terminal is not one of the connected fugue-server, which streams the Feishu topics",
                code: .notFound
            )
        }
        return reply
    }

    private static func stringArg(_ args: [String: ConfigurationValue], _ key: String) -> String? {
        if case .string(let value) = args[key] { return value }
        return nil
    }
}
