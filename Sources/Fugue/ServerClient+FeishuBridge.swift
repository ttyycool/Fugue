import Foundation

/// `feishu.set_config`'s `bridge`: the bridge preferences fugue-server's bridge acts on
/// (`fugue_feishu::bridge::settings::BridgeSettings`). Servers before `feishu_launcher.v1`
/// ignore it. The settings that are fixed now (`FeishuBridgePreferences.retiredKeys`; the
/// server's `RETIRED_KEYS`) are not sent, and not read from the server's copy either.
struct ServerFeishuBridgeSettingsDTO: Codable, Equatable, Sendable {
    var auto_bind_agent_panes: Bool
    var allow_inbound_control: Bool
    var default_launcher_agent: String
    var allow_guest_read_only_web_terminal: Bool
    var group_session_layout: String
    var group_mention_free: Bool
    var repost_finished_turn_cards: Bool
    var card_footer_extension_command: String
    var card_footer_extension_refresh_seconds: Int
    /// The hosted user OAuth's callback port (`feishu_oauth.v1`).
    var user_oauth_callback_port: Int = 14580
}

extension FeishuBridgeCoordinator {
    /// The server's feature for its Feishu launcher: the owner's new messages (`/new`, any text
    /// or image) are answered by fugue-server and never offered to this app.
    nonisolated static let serverLauncherFeature = "feishu_launcher.v1"

    nonisolated static func serverBridgeSettings(_ prefs: FeishuBridgePreferences) -> ServerFeishuBridgeSettingsDTO {
        ServerFeishuBridgeSettingsDTO(
            auto_bind_agent_panes: prefs.autoBindAgentPanes,
            allow_inbound_control: prefs.allowInboundControl,
            default_launcher_agent: prefs.defaultLauncherAgent,
            allow_guest_read_only_web_terminal: prefs.allowGuestReadOnlyWebTerminal,
            group_session_layout: prefs.groupSessionLayout.rawValue,
            group_mention_free: prefs.groupMentionFree,
            repost_finished_turn_cards: prefs.repostFinishedTurnCards,
            card_footer_extension_command: prefs.cardFooterExtensionCommand,
            card_footer_extension_refresh_seconds: prefs.cardFooterExtensionRefreshSeconds,
            user_oauth_callback_port: prefs.userOAuthCallbackPort
        )
    }
}
