import Foundation

/// One server setting the sidebar's search finds, as the Terminal's Settings index its own: the
/// page and section it is in, its title and a one-line description, and extra words to match.
/// Choosing a result opens its page, scrolled to `target` when the page has sections.
///
/// The entries of the pages the Terminal's Settings also have carry its ids, targets, titles,
/// sections and descriptions (`SettingsSearchEntry` in `Sources/Fugue/SettingsNavigation.swift`;
/// `ServerSettingsDriftTests` compares them), and every target is an id its page has. Target Chat
/// ID and the card footer script are rows inside Feishu's Advanced disclosure: their targets are
/// the rows' own ids, which open it (`FeishuAdvancedDisclosure`).
public struct ServerSettingsSearchEntry: Identifiable {
    public let id: String
    public var target: String? = nil
    public let page: ServerSettingsPage
    public let section: String?
    public let title: String
    public let detail: String
    public var keywords: String = ""

    /// "Remote Hosts › Relay Server", in the settings language.
    public var breadcrumb: String { SL(page.title) + (section.map { " › " + SL($0) } ?? "") }

    /// The entries whose words (English or the settings language) hold every word of `query`;
    /// those whose title holds them all come first, each group in index order.
    public static func matches(_ query: String) -> [ServerSettingsSearchEntry] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        func both(_ english: String) -> String { english + " " + SL(english) }
        let matches = all.filter { entry in
            let haystack = [entry.title, entry.page.title, entry.section ?? "", entry.detail, entry.keywords].map(both)
                .joined(separator: " ")
            return words.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }
        let titled = matches.filter { entry in words.allSatisfy { both(entry.title).localizedCaseInsensitiveContains($0) } }
        return titled + matches.filter { entry in !titled.contains { $0.id == entry.id } }
    }

    static let all: [ServerSettingsSearchEntry] = [
        .init(id: "server-status", page: .server, section: "Fugue Server", title: "Fugue Server",
              detail: "The server's state, version, uptime, terminals, log and settings file.",
              keywords: "status version uptime log restart pid"),
        .init(id: "server-port", page: .server, section: "Network", title: "Web port",
              detail: "The port browsers, phones and other Fugue apps connect to.", keywords: "http port listen"),
        .init(id: "server-lan", page: .server, section: "Network", title: "Allow LAN access",
              detail: "Let devices on this network reach the server.", keywords: "lan network wifi bind"),
        .init(id: "server-name", page: .server, section: "Network", title: "Name",
              detail: "The name other machines see for this server.", keywords: "name node machine"),
        .init(id: "server-token", page: .server, section: "Network", title: "Access token",
              detail: "The token other machines need to control this server.", keywords: "token password secret"),
        .init(id: "coding-agents", target: "coding-agents", page: .integrations, section: "Coding Agents", title: "Integrate with available agents",
              detail: "Installs a Fugue skill and session hooks for supported agents, and connects to their status line to read usage limits",
              keywords: "claude code codex traex trae antigravity agy cursor skill hooks integrate available agents"),
        .init(id: "agent-commands", target: "agent-commands", page: .agentCommands, section: "Coding Agents", title: "Agent Commands",
              detail: "Register your own alias or script for a coding agent, to choose it for new sessions and reopen its sessions with it.",
              keywords: "agent command alias script wrapper function register account config folder claude codex traex agy cursor 命令 别名 脚本 登记 账号 配置目录"),
        .init(id: "session-naming", target: "session-naming", page: .integrations, section: "Coding Agents", title: "Let agents name tabs",
              detail: "Agents label the tab after the task they're working on",
              keywords: "coding agents tab naming session naming label task name tabs name sessions"),
        .init(id: "web-shell-permanent", target: "web-shell", page: .integrations, section: "Web Shell", title: "Permanent Web Shell URL",
              detail: "Open your Fugue workspace from any browser or phone with a persistent link and QR code.",
              keywords: "web shell permanent url link qr code browser phone pwa"),
        .init(id: "feishu-bridge", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Feishu",
              detail: "Connect a Feishu or Lark bot in one scan to stream agent terminal output in thread segments and reply with prompts",
              keywords: "feishu lark bot connect scan qr app id secret bridge"),
        .init(id: "feishu-target-chat-id", target: FeishuPage.targetChatRowID, page: .integrations, section: "Feishu", title: "Target Chat ID",
              detail: "Defaults to Direct Message. Override with a group Chat ID (oc_…) or Open ID (ou_…).",
              keywords: "feishu lark chat id open id dm direct message group target advanced 高级"),
        .init(id: "feishu-permissions", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Bot Permissions",
              detail: "Check granted permissions or add missing ones in one scan",
              keywords: "feishu lark scopes permissions grant"),
        .init(id: "feishu-dual-track", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Auto-sync desktop agent sessions",
              detail: "Publish each agent window to Feishu and stream its terminal output in segments",
              keywords: "feishu lark sync auto claude codex traex trae"),
        .init(id: "feishu-group-flat-chat", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Flat chat in groups",
              detail: "Bind each group to one terminal tab: messages to the bot go to that tab and its output posts as ordinary messages. Use /bind and /unbind in the group, or the tab's menu. Direct messages keep topics.",
              keywords: "feishu lark flat chat group bind unbind terminal tab topic thread"),
        .init(id: "feishu-repost-finished-replies", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Repost finished replies",
              detail: "When a turn ends, its final card is sent again as a new message and the card that showed the turn's progress is recalled. Feishu shows no unread badge or @mention alert for a card that is only updated; the chat shows that the bot recalled a message.",
              keywords: "feishu lark unread notification notify mention alert repost resend recall final reply card turn"),
        .init(id: "feishu-personal-trigger", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Personal slash trigger (/fugue, /ai)",
              detail: "Listen for your own /fugue or /ai messages in Feishu and reply directly to the original message with your fixed AI suffix.",
              keywords: "feishu lark personal trigger prefix agent model effort slash /fugue /ai 飞书 个人 斜杠 触发 前缀"),
        .init(id: "feishu-group-mention-free", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Mention-free group messages",
              detail: "Replies inside a session's topic and messages in a bound flat group reach the agent without @mentioning the bot. Only you and granted collaborators count; starting a session still needs an @mention.",
              keywords: "feishu lark mention at free group topic thread"),
        .init(id: "feishu-show-tool-calls", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Include tool calls",
              detail: "Show collapsible tool call panels (shell commands, file reads, and edits) in Feishu cards",
              keywords: "feishu lark tool calls bash read edit panel output"),
        .init(id: "feishu-show-thinking", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Include thinking process",
              detail: "Show agent reasoning and thinking summaries in Feishu cards",
              keywords: "feishu lark thinking reasoning thought chain cot output"),
        .init(id: "feishu-card-footer-extension", target: FeishuPage.cardFooterScriptRowID, page: .integrations, section: "Feishu",
              title: "Custom card footer script",
              detail: "Run a local shell script periodically in the background and append its output segments to Feishu card footers",
              keywords: "feishu lark footer script extension custom command quota refresh interval advanced 刷新 高级"),
        .init(id: "feishu-user-oauth", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "User OAuth for Agents",
              detail: "Host your Feishu user token in Fugue so agents create docs and call user-scoped APIs as you, with automatic keepalive refresh.",
              keywords: "feishu lark oauth user token auth login scope keepalive refresh agent docx"),
        .init(id: "feishu-grants", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Collaborator Grants",
              detail: "People allowed to drive your terminals from Feishu.",
              keywords: "collaborator grant share revoke"),
        .init(id: "feishu-server-only", target: "feishu-bridge", page: .integrations, section: "Feishu", title: "Default agent",
              detail: "The agent the launcher card picks first when you start a session from Feishu (/new).",
              keywords: "launcher agent default owner allow control inbound"),
        .init(id: "feishu-scheduled-tasks", target: "feishu-scheduled-tasks", page: .schedules, section: nil, title: "Scheduled Tasks",
              detail: "Run recurring cron, interval, or one-shot Feishu agent tasks with optional China statutory workday calendar filtering",
              keywords: "feishu lark schedule scheduled tasks cron timer recurring interval workday holiday calendar china cn"),
        .init(id: "feishu-schedule-defaults", target: "feishu-schedule-defaults", page: .schedules, section: nil, title: "Schedule Defaults",
              detail: "Configure default target, title template, time zone, idle tab close, max run timeout, failure alert threshold, dedicated workspace, and China work calendar auto-updates",
              keywords: "feishu lark schedule scheduled tasks cron defaults target title template timezone time zone idle close max run timeout failure alert dedicated workspace calendar"),
        .init(id: "remote-hosts", target: "remote-hosts", page: .remoteHosts, section: "Remote Hosts", title: "Remote Hosts",
              detail: "Add a Fugue HTTP, HTTPS, or SSH address to use its sessions in every window.",
              keywords: "remote host server ssh http https websocket tunnel connect devbox linux windows configured hosts add machine"),
        .init(id: "remote-hosts-relay", target: "remote-hosts-relay", page: .remoteHosts, section: "Relay Server", title: "Relay Server",
              detail: "Register this Mac's Fugue Server with one relay: address, access token and the name other machines see. Feishu web terminal links use it too.",
              keywords: "relay forward proxy tunnel token address node name feishu lark web terminal"),
        .init(id: "remote-hosts-discovery", target: "remote-hosts-discovery", page: .remoteHosts, section: "Machines on the Relay",
              title: "Machines on the Relay",
              detail: "See the other Fugue Servers on your relay and connect to one with its token.",
              keywords: "relay discover discovery nodes machines online list"),
        .init(id: "remote-hosts-this-mac", target: "remote-hosts-this-mac", page: .remoteHosts, section: "Connect to This Mac",
              title: "Connect to This Mac",
              detail: "Show this Mac's pairing link and QR code, and copy its token, so another machine can connect.",
              keywords: "pair pairing qr code link token share this mac"),
    ]
}
