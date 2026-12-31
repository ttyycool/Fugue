import AppKit
import SwiftUI

/// Integrations › Feishu, laid out as the Terminal's Settings lay it out (`FeishuBridgeSettingsView`):
/// the heading with the connection's state; without a bot the one-scan card with "Use an existing
/// bot"; with one, a single card of the bot, its permissions, what it syncs and shows, the user
/// OAuth, the relay and, folded under Advanced, where it writes and the card footer script; then
/// the collaborators. All of it is the server's Feishu configuration (`feishu.get_config` /
/// `feishu.update_config`, `feishu.registration.*`, `feishu.permissions.audit`, `feishu.cli`,
/// `feishu.grants.*`).
///
/// The rows, their order and their wording are the Terminal's; `ServerSettingsDriftTests`
/// (FugueTests) fails when the Terminal's page names an item this one does not.
struct FeishuPage: View {
    @ObservedObject var store: ServerSettingsStore
    var openSchedules: () -> Void
    var openRemoteHosts: () -> Void = {}
    /// The setting the page was asked to show (`SettingsHistory.focusTarget`) and the request's
    /// number: a row inside Advanced opens the disclosure.
    var focusTarget: String? = nil
    var focusRevision: UInt64 = 0
    @Environment(\.serverSettingsHosting) private var hosting
    @StateObject private var registration = FeishuRegistrationModel()
    @StateObject private var topUp = PermissionTopUpModel()
    @State private var showManualSetup = false
    /// Advanced starts collapsed every time the page opens.
    @State private var advanced = FeishuAdvancedDisclosure()
    @State private var showReconfigurePanel = false
    @State private var showManualEditInReconfigure = false
    @State private var draftDomain = "feishu"
    @State private var draftAppID = ""
    @State private var draftAppSecret = ""
    @State private var showSecret = false
    @State private var connectingManualBot = false
    @State private var draftTargetID = ""
    @State private var targetValidationError: String?
    @State private var copiedPermissions = false
    @State private var note: String?

    private var config: FeishuConfigDocument? { store.feishuConfig }
    private var status: FeishuStatusDTO? { store.feishuStatus }
    private var hasBot: Bool { config?.hasCredentials ?? false }
    private var enabled: Bool { config?.enabled ?? false }
    private var busy: Bool { store.busy.contains(.feishu) }
    private var target: String { (config?.receiveID ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The agents a session can start with, in the Terminal's order (`FeishuLauncherAgent`).
    static let launcherAgents: [(id: String, label: String)] = [
        ("codex", "Codex"), ("traex", "TRAE"), ("claude", "Claude Code"), ("antigravity", "Antigravity"),
        ("cursor", "Cursor"),
    ]

    /// The line under the card once a bot is connected by its App ID and secret: ready when it
    /// has somewhere to write, else how to pair it.
    static func connectedNote(target: String) -> String {
        target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? SL("Bot connected! Send a direct message to it in Feishu, then confirm the pairing request on this Mac.")
            : SL("Bot connected and ready.")
    }

    /// The line under the card once the target was applied (`applied` as it was sent).
    static func targetNote(_ applied: String) -> String {
        let target = applied.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty { return SL("Cleared target conversation. Send a direct message to the bot in Feishu to pair automatically.") }
        return target.hasPrefix("oc_") ? SL(format: "Switched target Chat ID to %@.", target) : SL("Switched target to Direct Message.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(SL("Feishu"))
                    .font(.system(size: 13, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                SettingsStatusDot(color: statusColor, text: statusText)
                    .accessibilityIdentifier("fugue-feishu-connection-status")
            }
            .padding(.horizontal, 10)

            if !hasBot {
                unconnectedSetupCard
            } else {
                connectedMainCard
                if showReconfigurePanel { reconfigureCard }
            }

            if let banner = store.errors[.feishu] ?? status?.last_error ?? note {
                Text(banner)
                    .font(.system(size: 11))
                    .foregroundStyle(store.errors[.feishu] != nil || status?.last_error != nil ? Color.red : Color.secondary)
                    .padding(.horizontal, 10)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("fugue-feishu-status-banner")
            }

            if hasBot, enabled, !store.grants.isEmpty {
                collaboratorGrantsCard
                SSErrorText(text: store.errors[.feishuGrants])
            }

            if hasBot, enabled, hosting.showsFeishuServerRows {
                FeishuServerOnlyCard(store: store)
            }

            if let accessory = hosting.feishuAccessory { accessory() }
        }
        .id("feishu-bridge")
        .onAppear {
            syncDraftFromConfig()
            advanced.settle(target: focusTarget, revision: focusRevision)
        }
        .onChange(of: focusRevision) { _, _ in advanced.settle(target: focusTarget, revision: focusRevision) }
        .onChange(of: target) { _, value in
            if draftTargetID != value {
                draftTargetID = value
                targetValidationError = nil
            }
        }
        .onChange(of: registration.phase) { _, phase in
            if phase == .completed { note = SL("Personal bot created and connected automatically.") }
        }
        .task(id: config?.appID) {
            if hasBot, store.permissionAudit == nil, store.supports(ServerSettingsFeature.feishuPermissions) {
                await store.auditFeishuPermissions()
            }
        }
        // The bot's groups, for the line under its name and Target Chat ID's menu: read while the
        // card shows its rows, whether or not Advanced is open.
        .task(id: enabled ? config?.appID : nil) {
            if hasBot, enabled, store.feishuChats.isEmpty { await store.refreshFeishuChats() }
        }
    }

    // MARK: Status

    /// The Terminal's words for the connection: Not connected, Paused, Waiting to pair, then the
    /// connection's own state.
    static func statusText(config: FeishuConfigDocument?, status: FeishuStatusDTO?) -> String {
        guard let config else { return SL("Reading Fugue Server's settings…") }
        if !config.hasCredentials { return SL("Not connected") }
        if !config.enabled { return SL("Paused") }
        let state = status?.connection_state ?? ""
        if state == "connected" {
            return config.receiveID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? SL("Waiting to pair") : SL("Connected")
        }
        if state.hasPrefix("reconnecting") { return SL("Reconnecting…") }
        if state == "connecting" { return SL("Connecting…") }
        if state.hasPrefix("failed") || state.hasPrefix("error") { return SL("Connection failed") }
        return SL("Disconnected")
    }

    private var statusText: String { Self.statusText(config: config, status: status) }

    private var statusColor: Color {
        guard let config, config.hasCredentials else { return .secondary.opacity(0.4) }
        if !config.enabled { return .secondary.opacity(0.45) }
        let state = status?.connection_state ?? ""
        if state == "connected" { return target.isEmpty ? .orange : .green }
        if state.hasPrefix("failed") || state.hasPrefix("error") { return .red }
        return .orange
    }

    /// The line under the bot's name, as the Terminal's `humanTargetDescription`.
    static func targetDescription(config: FeishuConfigDocument?, chats: [FeishuChatDTO]) -> String {
        guard let config else { return "" }
        if !config.enabled { return SL("Sync paused") }
        let target = config.receiveID.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.isEmpty { return SL("Send any message to the bot in Feishu to pair automatically") }
        if config.receiveIDType == "open_id" || target.hasPrefix("ou_") { return SL("Direct Message") }
        if let chat = chats.first(where: { $0.id == target }), !chat.name.isEmpty { return SL(format: "Group · %@", chat.name) }
        return SL("Paired conversation")
    }

    private var botAvatar: NSImage? {
        guard let path = store.options.botAvatarPath, store.transport.isLocal else { return nil }
        return NSImage(contentsOfFile: path)
    }

    // MARK: - Without a bot

    private var unconnectedSetupCard: some View {
        SSCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    SettingsFeishuMark(size: 34, avatar: nil)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(SL("Connect Feishu in one scan"))
                            .font(.system(size: 13, weight: .medium))
                        Text(SL("Scan with Feishu on your phone to create a personal bot automatically — stream live agent window output in thread segments and reply to send prompts."))
                            .ssDetail()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                qrRegistrationContent(compact: false)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)

            SSCardRule()

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    syncDraftFromConfig()
                    showManualSetup.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text(SL("Use an existing bot (App ID & Secret)"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: showManualSetup ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("fugue-feishu-toggle-manual")

            if showManualSetup {
                SSCardRule()
                manualCredentialsEditor(onConnected: { showManualSetup = false })
                    .padding(12)
            }
        }
        .accessibilityIdentifier("fugue-feishu-onboarding-card")
    }

    // MARK: - With a bot

    private var connectedMainCard: some View {
        SSCard {
            HStack(alignment: .center, spacing: 10) {
                SettingsFeishuMark(size: 32, avatar: botAvatar)
                VStack(alignment: .leading, spacing: 2) {
                    Text(status?.bot_name ?? SL("Feishu Bot"))
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(Self.targetDescription(config: config, chats: store.feishuChats))
                        .ssDetail()
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if busy || connectingManualBot {
                    ProgressView().controlSize(.small)
                }
                if enabled {
                    Button(showReconfigurePanel ? SL("Done") : SL("Change Bot…")) {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            syncDraftFromConfig()
                            showReconfigurePanel.toggle()
                            if !showReconfigurePanel { showManualEditInReconfigure = false }
                        }
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("fugue-feishu-reconfigure")
                }
                Toggle(SL("Enable Feishu"), isOn: Binding(
                    get: { enabled },
                    set: { value in
                        if !value { showReconfigurePanel = false }
                        Task { await store.patchFeishu(["enabled": value]) }
                    }))
                    .labelsHidden()
                    .toggleStyle(SSSwitchToggleStyle())
                    .controlSize(.mini)
                    .disabled(busy)
                    .accessibilityIdentifier("fugue-feishu-bridge-enabled")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)

            if enabled {
                if store.supports(ServerSettingsFeature.feishuPermissions) {
                    SSCardRule()
                    botPermissionsSection
                }
                SSCardRule()
                bridgeSwitch("auto_bind_agent_panes", true, "Auto-sync desktop agent sessions",
                             "Publish each agent window to Feishu and stream its terminal output in segments", "fugue-feishu-auto-bind")
                SSCardRule()
                SettingsDetailSwitchRow(
                    title: "Flat chat in groups",
                    subtitle: "Bind each group to one terminal tab: messages to the bot go to that tab and its output posts as ordinary messages. Use /bind and /unbind in the group, or the tab's menu. Direct messages keep topics.",
                    isOn: Binding(get: { flatGroups },
                                  set: { value in Task { await store.setFeishuBridge("group_session_layout", value ? "flat" : "topic") } }),
                    identifier: "fugue-feishu-group-flat-chat", disabled: busy)
                SSCardRule()
                bridgeSwitch("group_mention_free", true, "Mention-free group messages",
                             "Replies inside a session's topic and messages in a bound flat group reach the agent without @mentioning the bot. Only you and granted collaborators count; starting a session still needs an @mention.",
                             "fugue-feishu-group-mention-free",
                             warning: mentionFree && store.permissionAudit?.missing.contains("im:message.group_msg") == true
                                ? "Feishu only delivers these messages once the app has the im:message.group_msg scope." : nil)
                SSCardRule()
                SettingsDetailSwitchRow(
                    title: "Include tool calls",
                    subtitle: "Show collapsible tool call panels (shell commands, file reads, and edits) in Feishu cards",
                    isOn: Binding(get: { config?.showTools ?? true }, set: { value in Task { await store.patchFeishu(["show_tools": value]) } }),
                    identifier: "fugue-feishu-show-tool-calls", disabled: busy)
                SSCardRule()
                SettingsDetailSwitchRow(
                    title: "Include thinking process", subtitle: "Show agent reasoning and thinking summaries in Feishu cards",
                    isOn: Binding(get: { config?.showThinking ?? true }, set: { value in Task { await store.patchFeishu(["show_thinking": value]) } }),
                    identifier: "fugue-feishu-show-thinking", disabled: busy)
                SSCardRule()
                bridgeSwitch("repost_finished_turn_cards", false, "Repost finished replies",
                             "When a turn ends, its final card is sent again as a new message and the card that showed the turn's progress is recalled. Feishu shows no unread badge or @mention alert for a card that is only updated; the chat shows that the bot recalled a message.",
                             "fugue-feishu-repost-finished-replies")
                SSCardRule()
                scheduledTasksMovedRow
                if store.supports(ServerSettingsFeature.feishuOAuth) {
                    SSCardRule()
                    FeishuUserOAuthSection(store: store)
                }
                if store.supports(ServerSettingsFeature.feishuSendAsUser) {
                    SSCardRule()
                    bridgeSwitch("allow_send_as_user", false, "Allow sending Feishu messages as me",
                                 "Confirm every message in a private chat with your bot. Agents cannot request the sending token.",
                                 "fugue-feishu-user-send-enabled")
                    if config?.bridgeBool("allow_send_as_user", default: false) == true {
                        FeishuSendAsUserSection(store: store)
                            .id([config?.appID, config?.domain, status?.owner_open_id, status?.receive_id])
                        bridgeSwitch("send_as_user_allow_external", false, "Allow external group chats",
                                     "Allow confirmation requests for groups with members outside your organization.",
                                     "fugue-feishu-user-send-external")
                    }
                }
                if store.supports(ServerSettingsFeature.feishuPersonalTrigger) {
                    SSCardRule()
                    FeishuPersonalTriggerSection(store: store)
                        .id(config?.bridge["send_as_user_provider"] as? String)
                }
                SSCardRule()
                relayMovedRow
                SSCardRule()
                advancedSection
            }
        }
    }

    // MARK: - Advanced

    /// Settings-search targets of the rows inside Advanced: opening one expands the disclosure
    /// and the page scrolls to the row (`ServerSettingsSearchEntry`, `ServerSettingsPageView`).
    static let targetChatRowID = "feishu-target-chat-id"
    static let cardFooterScriptRowID = "feishu-card-footer-extension"
    static let advancedRowIDs: Set<String> = [targetChatRowID, cardFooterScriptRowID]
    static let advancedToggleIdentifier = "fugue-feishu-advanced-toggle"

    /// The rarely changed rows, folded away: where the bot writes and the card footer script.
    @ViewBuilder
    private var advancedSection: some View {
        let expanded = advanced.isExpanded(target: focusTarget, revision: focusRevision)
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                advanced.toggle(target: focusTarget, revision: focusRevision)
            }
        } label: {
            HStack(spacing: 6) {
                Text(SL("Advanced"))
                Spacer()
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(Self.advancedToggleIdentifier)
        .accessibilityValue(SL(expanded ? "Expanded" : "Collapsed"))

        if expanded {
            SSCardRule()

            targetConversationSection
                .id(Self.targetChatRowID)

            SSCardRule()

            FeishuCardFooterScriptRow(store: store)
                .id(Self.cardFooterScriptRowID)
        }
    }

    private var flatGroups: Bool { config?.groupLayoutFlat ?? false }
    private var mentionFree: Bool { config?.bridgeBool("group_mention_free", default: true) ?? true }

    private func bridgeSwitch(_ key: String, _ fallback: Bool, _ title: String, _ subtitle: String, _ identifier: String,
                              warning: String? = nil) -> some View {
        SettingsDetailSwitchRow(
            title: title, subtitle: subtitle, warning: warning,
            isOn: Binding(get: { config?.bridgeBool(key, default: fallback) ?? fallback },
                          set: { value in Task { await store.setFeishuBridge(key, value) } }),
            identifier: identifier, disabled: busy)
    }

    // MARK: Scheduled tasks and the relay live on other pages

    private var scheduledTasksMovedRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SL("Scheduled Tasks"))
                Text(SL("Scheduled task settings have moved to the Scheduled Tasks page."))
                    .ssDetail()
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(SL("Go to Scheduled Tasks"), action: openSchedules)
                .controlSize(.small)
                .accessibilityIdentifier("fugue-feishu-open-scheduled-tasks")
        }
        .padding(10)
        .accessibilityIdentifier("fugue-feishu-scheduled-tasks-link-row")
    }

    private var relayMovedRow: some View {
        let relay = RelayStatusLine.make(store.config, readError: store.errors[.relay] ?? store.errors[.server])
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SL("Relay Server"))
                HStack(spacing: 5) {
                    Circle()
                        .fill(relay.color)
                        .frame(width: 7, height: 7)
                    Text(relay.text)
                        .ssDetail()
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("fugue-feishu-relay-status")
                }
            }
            Spacer(minLength: 8)
            Button(SL("Set Up in Remote Hosts"), action: openRemoteHosts)
                .controlSize(.small)
                .accessibilityIdentifier("fugue-feishu-open-remote-hosts")
        }
        .padding(10)
        .accessibilityIdentifier("fugue-feishu-relay-row")
    }

    // MARK: Target Chat ID

    private var targetDraftDirty: Bool { draftTargetID.trimmingCharacters(in: .whitespacesAndNewlines) != target }

    private var targetConversationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SL("Target Chat ID"))
                    Text(SL("Defaults to Direct Message. Enter a group Chat ID (oc_…) or Open ID (ou_…) to override."))
                        .ssDetail()
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                SettingsBoxedField {
                    HStack(spacing: 0) {
                        TextField("ou_… / oc_…", text: $draftTargetID)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.trailing)
                            .font(.system(size: 12, design: .monospaced))
                            .onChange(of: draftTargetID) { _, _ in targetValidationError = nil }
                            .onSubmit(applyTargetID)
                            .padding(.leading, 6)
                            .padding(.trailing, 6)
                            .accessibilityIdentifier("fugue-feishu-target-id")

                        Rectangle()
                            .fill(Color.primary.opacity(0.10))
                            .frame(width: 1, height: 14)

                        Menu {
                            Button {
                                let owner = (config?.ownerOpenID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                draftTargetID = owner
                                applyTargetID()
                            } label: {
                                Label(SL("Direct Message"), systemImage: "person.fill")
                            }
                            if !store.feishuChats.isEmpty {
                                Divider()
                                ForEach(store.feishuChats) { chat in
                                    Button {
                                        draftTargetID = chat.id
                                        applyTargetID()
                                    } label: {
                                        Text(chat.displayLabel)
                                    }
                                }
                            }
                            Divider()
                            Button {
                                Task { await store.refreshFeishuChats() }
                            } label: {
                                Label(SL("Refresh Groups"), systemImage: "arrow.clockwise")
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(SL("Choose Direct Message or a discovered group chat"))
                        .accessibilityIdentifier("fugue-feishu-target-picker")
                    }
                    .frame(width: 220, height: 24)
                }
            }

            if targetDraftDirty || targetValidationError != nil {
                HStack(alignment: .center, spacing: 8) {
                    if let targetValidationError {
                        Text(targetValidationError)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("fugue-feishu-target-error")
                    }
                    Spacer(minLength: 8)
                    if targetDraftDirty {
                        Button(SL("Apply"), action: applyTargetID)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .accessibilityIdentifier("fugue-feishu-target-apply")
                    }
                }
            }
        }
        .padding(10)
    }

    private func applyTargetID() {
        let draft = draftTargetID
        Task {
            targetValidationError = await store.setFeishuTarget(draft)
            if targetValidationError == nil {
                draftTargetID = target
                note = Self.targetNote(draft)
            }
        }
    }

    // MARK: Bot Permissions

    private var audit: FeishuPermissionAudit? { store.permissionAudit }

    private var permissionStatusColor: Color {
        switch audit?.status {
        case "complete": return .green
        case "missing", "needs_self_manage": return .orange
        case "unavailable": return .secondary.opacity(0.6)
        default: return .secondary.opacity(0.45)
        }
    }

    private var permissionSummaryText: String {
        if store.auditingPermissions { return SL("Checking granted bot permissions…") }
        return audit?.summary ?? SL("Check granted permissions or add missing ones in one scan")
    }

    private var botPermissionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(permissionStatusColor)
                            .frame(width: 7, height: 7)
                        Text(SL("Bot Permissions"))
                    }
                    Text(permissionSummaryText)
                        .ssDetail()
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("fugue-feishu-permissions-summary")
                }
                Spacer(minLength: 8)

                if store.auditingPermissions {
                    ProgressView().controlSize(.small)
                } else {
                    Button { Task { await store.auditFeishuPermissions() } } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(SL("Recheck Permissions"))
                    .accessibilityLabel(SL("Recheck Permissions"))
                    .accessibilityIdentifier("fugue-feishu-recheck-permissions")
                }

                if !topUp.isActive {
                    if audit?.needsAttention == true {
                        Button { startTopUp() } label: {
                            Label(SL("One-Click Grant"), systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityIdentifier("fugue-feishu-grant-permissions")
                    } else if audit == nil || audit?.status == "unconfigured" {
                        Button(SL("Check Permissions")) { Task { await store.auditFeishuPermissions() } }
                            .controlSize(.small)
                            .accessibilityIdentifier("fugue-feishu-check-permissions")
                    } else if audit?.status == "unavailable" {
                        Button(SL("One-Click Grant")) { startTopUp() }
                            .controlSize(.small)
                            .accessibilityIdentifier("fugue-feishu-grant-permissions")
                    }
                }
            }

            if let missing = audit?.missing, !missing.isEmpty, audit?.needsAttention == true {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(missing, id: \.self) { scope in
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(scope)
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.primary)
                                Text(FeishuScopes.description(scope))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 8)
                            Button(SL("Open")) {
                                if let url = FeishuScopes.consoleURL(domain: config?.domain ?? "feishu", appID: config?.appID ?? "", scope: scope) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.mini)
                            .accessibilityIdentifier("fugue-feishu-scope-link-\(scope)")
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
            }

            permissionTopUpInlineView
        }
        .padding(10)
        .accessibilityIdentifier("fugue-feishu-permissions-section")
    }

    private func startTopUp() {
        note = nil
        topUp.start(store: store)
    }

    private func startRegistration() {
        note = nil
        registration.start(store: store, domain: config?.domain ?? draftDomain)
    }

    @ViewBuilder private var permissionTopUpInlineView: some View {
        switch topUp.phase {
        case .idle:
            EmptyView()
        case .starting:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(SL("Generating Feishu permission QR code…"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(SL("Cancel")) { topUp.cancel() }
                    .controlSize(.small)
            }
            .padding(8)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
        case .showing(let url):
            HStack(alignment: .center, spacing: 12) {
                if let image = ServerSettingsQRCode.image(for: url, dimension: 136) {
                    SettingsQRTile(image: image, side: 136, padding: 6)
                        .accessibilityIdentifier("fugue-feishu-permission-qr-image")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(SL("Scan to grant missing permissions"))
                        .font(.system(size: 12, weight: .semibold))
                    Text(SL("Scan with Feishu or open in browser to confirm the additional permissions for this bot."))
                        .ssDetail()
                        .fixedSize(horizontal: false, vertical: true)
                    if let hint = topUp.hint, !hint.isEmpty {
                        Text(hint)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityIdentifier("fugue-feishu-permission-qr-hint")
                    }
                    HStack(spacing: 8) {
                        Button(SL("Open in Browser")) { if let link = URL(string: url) { NSWorkspace.shared.open(link) } }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .accessibilityIdentifier("fugue-feishu-open-permission-qr-url")
                        Button(SL("Cancel")) { topUp.cancel() }
                            .controlSize(.small)
                            .accessibilityIdentifier("fugue-feishu-cancel-permission-topup")
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
        case .finished(let message, let isError):
            if isError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(SL("Try Again")) { startTopUp() }
                        .controlSize(.small)
                }
                .padding(8)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("fugue-feishu-permission-topup-result")
            } else {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-feishu-permission-topup-result")
            }
        }
    }

    // MARK: - Switch or Update Bot

    private var reconfigureCard: some View {
        SSCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(SL("Switch or Update Bot"))
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Button {
                        showReconfigurePanel = false
                        showManualEditInReconfigure = false
                        note = nil
                        Task { await store.patchFeishu(["enabled": false, "app_id": "", "app_secret": ""]) }
                    } label: {
                        Text(SL("Disconnect"))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("fugue-feishu-disconnect")
                }

                qrRegistrationContent(compact: true)

                Divider().opacity(0.5)

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        syncDraftFromConfig()
                        showManualEditInReconfigure.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(SL("Edit App ID & Secret manually"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: showManualEditInReconfigure ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showManualEditInReconfigure {
                    manualCredentialsEditor(onConnected: {
                        showManualEditInReconfigure = false
                        showReconfigurePanel = false
                    })
                }
            }
            .padding(12)
        }
    }

    // MARK: - The QR code and the manual fields

    @ViewBuilder private func qrRegistrationContent(compact: Bool) -> some View {
        switch registration.phase {
        case .idle, .completed:
            HStack(spacing: 8) {
                Button {
                    startRegistration()
                } label: {
                    Label(compact ? SL("Scan QR for New Bot") : SL("Scan QR to Connect"), systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!store.supports(ServerSettingsFeature.feishuRegistration))
                .accessibilityIdentifier("fugue-feishu-start-one-click")
                Spacer()
            }
        case .starting:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(SL("Generating Feishu QR code…"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(SL("Cancel")) { registration.cancel() }
            }
        case .showing(let url):
            HStack(alignment: .center, spacing: 14) {
                if let image = ServerSettingsQRCode.image(for: url, dimension: 136) {
                    SettingsQRTile(image: image, side: 136, padding: 7)
                        .accessibilityIdentifier("fugue-feishu-qr-image")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(SL("Scan with Feishu on your phone"))
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(SL("Tap Confirm on your phone — Fugue will connect and message you on Feishu automatically."))
                        .ssDetail()
                        .fixedSize(horizontal: false, vertical: true)
                    if let hint = registration.hint, !hint.isEmpty {
                        Text(hint)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .accessibilityIdentifier("fugue-feishu-qr-hint")
                    }
                    HStack(spacing: 8) {
                        Button(SL("Open in Browser")) { if let link = URL(string: url) { NSWorkspace.shared.open(link) } }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("fugue-feishu-open-qr-url")
                        Button(SL("Cancel")) { registration.cancel() }
                            .accessibilityIdentifier("fugue-feishu-cancel-one-click")
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
        case .failed(let message):
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                Button(SL("Try Again")) { startRegistration() }
            }
        }
    }

    private func manualCredentialsEditor(onConnected: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(SL("Platform"))
                    .font(.system(size: 12))
                Spacer()
                Picker("", selection: $draftDomain) {
                    Text(SL("Feishu (CN)")).tag("feishu")
                    Text(SL("Lark (Global)")).tag("lark")
                }
                .labelsHidden()
                .frame(width: 190)
                .accessibilityIdentifier("fugue-feishu-domain-picker")
            }

            HStack {
                Text(SL("App ID"))
                    .font(.system(size: 12))
                Spacer()
                credentialField { TextField("cli_...", text: $draftAppID) }
                    .accessibilityIdentifier("fugue-feishu-app-id")
                    .frame(width: 210)
            }

            HStack {
                Text(SL("App Secret"))
                    .font(.system(size: 12))
                Spacer()
                HStack(spacing: 6) {
                    Group {
                        if showSecret {
                            credentialField { TextField(SL("App Secret"), text: $draftAppSecret) }
                        } else {
                            credentialField { SecureField("••••••••••••••••", text: $draftAppSecret) }
                        }
                    }
                    .accessibilityIdentifier("fugue-feishu-app-secret")
                    .frame(width: 184)
                    Button { showSecret.toggle() } label: {
                        Image(systemName: showSecret ? "eye.slash" : "eye")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(SL(showSecret ? "Hide App Secret" : "Show App Secret"))
                }
            }

            Text(SL("Enable Bot capability and choose WebSocket Long Connection under Events & Callbacks in the Developer Console. After connecting, send any message to the bot in Feishu to pair automatically."))
                .ssDetail()
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button(SL("Open Console")) {
                    if let url = FeishuScopes.manageAppURL(domain: draftDomain, appID: draftAppID) { NSWorkspace.shared.open(url) }
                }
                .accessibilityIdentifier("fugue-feishu-open-console")

                Button(copiedPermissions ? SL("Copied ✓") : SL("Copy Permissions JSON")) {
                    ssCopy(FeishuScopes.permissionImportJSON)
                    copiedPermissions = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { copiedPermissions = false }
                }
                .accessibilityIdentifier("fugue-feishu-copy-permissions")

                Spacer()

                Button {
                    let appID = draftAppID.trimmingCharacters(in: .whitespacesAndNewlines)
                    let secret = draftAppSecret.trimmingCharacters(in: .whitespacesAndNewlines)
                    let domain = draftDomain
                    connectingManualBot = true
                    note = nil
                    Task {
                        let ok = await store.patchFeishu(["app_id": appID, "app_secret": secret, "domain": domain, "enabled": true])
                        connectingManualBot = false
                        if ok {
                            draftAppSecret = ""
                            note = Self.connectedNote(target: target)
                            onConnected()
                        }
                    }
                } label: {
                    if connectingManualBot {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(SL("Connect Bot"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(draftAppID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || draftAppSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || connectingManualBot)
                .accessibilityIdentifier("fugue-feishu-connect-manual")
            }
        }
    }

    private func credentialField<Field: View>(@ViewBuilder _ field: @escaping () -> Field) -> some View {
        SettingsBoxedField(cornerStyle: .circular, stroke: 0.21) {
            field()
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        }
    }

    // MARK: - Collaborator Grants

    private var collaboratorGrantsCard: some View {
        SSCard {
            HStack {
                Text(SL("Collaborator Grants"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if store.grants.count > 1 {
                    Button(SL("Revoke All")) { Task { await store.revokeGrant(id: nil) } }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            ForEach(store.grants) { grant in
                SSCardRule()
                HStack(spacing: 10) {
                    Image(systemName: grant.granteeOpenID == "*" ? "person.3.fill" : "person.crop.circle.badge.checkmark")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(grant.granteeOpenID == "*" ? SL("All group members")
                             : (grant.granteeName.isEmpty ? grant.granteeOpenID : grant.granteeName))
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Text(Self.grantSummaryLine(grant))
                            .ssDetail()
                            .lineLimit(1)
                    }
                    Spacer()
                    Button(SL("Revoke")) { Task { await store.revokeGrant(id: grant.id) } }
                        .controlSize(.small)
                }
                .padding(10)
            }
        }
        .accessibilityIdentifier("fugue-feishu-collaborator-grants")
    }

    /// "This thread · 5 msg(s) left · No expiry", as the Terminal words a grant.
    static func grantSummaryLine(_ grant: FeishuGrantDTO, now: Date = Date()) -> String {
        let scope: String
        switch grant.scope {
        case "topic": scope = SL("This thread")
        case "chat": scope = SL("This group")
        default: scope = SL("Global")
        }
        let quota = grant.remainingMessages.map { SL(format: "%d msg(s) left", $0) } ?? SL("Unlimited msgs")
        let expiry: String
        if let end = grant.expiresAt.flatMap(SchedulesPage.parseDate) {
            expiry = SL(format: "%d min left", max(1, Int(ceil(end.timeIntervalSince(now) / 60.0))))
        } else {
            expiry = SL("No expiry")
        }
        return "\(scope) · \(quota) · \(expiry)"
    }

    private func syncDraftFromConfig() {
        draftDomain = config?.domain ?? "feishu"
        draftAppID = config?.appID ?? ""
        draftAppSecret = ""
        draftTargetID = target
        targetValidationError = nil
    }
}

/// Whether the Feishu card's Advanced disclosure shows its rows, as the Terminal's
/// `FeishuBridgeSettingsView` decides it (`showAdvanced`, `handledFocusRevision`): closed when the
/// page opens, opened and closed by hand, and opened by a request to show one of its rows (a
/// settings-search result). A request is the row's id and its number (`SettingsHistory.revision`),
/// so asking for the same row again opens Advanced again after it was closed by hand.
struct FeishuAdvancedDisclosure: Equatable {
    /// Opened by hand, or by a request that was settled.
    private(set) var shown = false
    /// The request already acted on; nil before the page has appeared.
    private(set) var handledRevision: UInt64?

    private func pending(_ revision: UInt64) -> Bool { handledRevision != revision }

    /// Whether the rows show. A request for one of them counts before it is settled, so the row
    /// is there in the same pass that brings the page up, when the page scrolls to it.
    func isExpanded(target: String?, revision: UInt64) -> Bool {
        shown || (pending(revision) && FeishuPage.advancedRowIDs.contains(target ?? ""))
    }

    /// Keeps Advanced open after a request opened it, until it is closed by hand.
    mutating func settle(target: String?, revision: UInt64) {
        guard pending(revision) else { return }
        if FeishuPage.advancedRowIDs.contains(target ?? "") { shown = true }
        handledRevision = revision
    }

    /// The heading was clicked.
    mutating func toggle(target: String?, revision: UInt64) {
        shown = !isExpanded(target: target, revision: revision)
        handledRevision = revision
    }
}

/// The relay's state in one line with its dot, as the Feishu card and the Remote Hosts page say
/// it (the Terminal's `RelayStatusPresentation`).
struct RelayStatusLine {
    var text: String
    var color: Color
    var bad = false

    /// `readError` is why the settings could not be read, shown while there are none to show.
    static func make(_ reply: ServerConfigReplyDTO?, readError: String? = nil) -> RelayStatusLine {
        guard let reply else {
            if let readError, !readError.isEmpty {
                return .init(text: SL(format: "Cannot read Fugue Server's settings: %@", readError), color: .red, bad: true)
            }
            return .init(text: SL("Reading Fugue Server's settings…"), color: .secondary.opacity(0.45))
        }
        let config = reply.inForce
        guard config.relay_enabled, !config.relay_url.trimmingCharacters(in: .whitespaces).isEmpty else {
            return .init(text: SL("Not connected to a relay"), color: .secondary.opacity(0.45))
        }
        let state = reply.relay?.state ?? ""
        if state == "connected" {
            if let url = reply.relay?.public_url, !url.isEmpty { return .init(text: SL(format: "Connected · %@", url), color: .green) }
            return .init(text: SL("Connected"), color: .green)
        }
        if let error = reply.relay?.error, !error.isEmpty {
            let lower = error.lowercased()
            let explained = lower.contains("unauthorized")
                ? SL("the relay refused the access token. Paste the token its deploy script printed.")
                : lower.contains("connection refused") ? SL("nothing answers at that address and port.") : error
            return .init(text: SL(format: "Cannot connect: %@", explained), color: .red, bad: true)
        }
        if state.hasPrefix("reconnecting") { return .init(text: SL("Reconnecting to the relay…"), color: .orange) }
        if state == "connecting" { return .init(text: SL("Connecting to the relay…"), color: .orange) }
        return .init(text: SL("Waiting for Fugue Server to connect to the relay…"), color: .orange)
    }
}

/// Settings the server keeps for Feishu that the Terminal's Settings have no row for (it sets the
/// default agent from the launcher card and never shows the other two). They stay reachable here,
/// in a card of their own after the Terminal's items.
struct FeishuServerOnlyCard: View {
    @ObservedObject var store: ServerSettingsStore
    private var config: FeishuConfigDocument? { store.feishuConfig }

    var body: some View {
        SSCard {
            SettingsDetailRow(title: "Default agent",
                              subtitle: "The agent the launcher card picks first when you start a session from Feishu (/new).") {
                Picker("", selection: Binding(get: { config?.defaultLauncherAgent ?? "codex" },
                                              set: { value in Task { await store.setFeishuBridge("default_launcher_agent", value) } })) {
                    ForEach(FeishuPage.launcherAgents, id: \.id) { Text(verbatim: $0.label).tag($0.id) }
                }
                .labelsHidden()
                .frame(width: 190)
                .accessibilityIdentifier("fugue-feishu-default-agent")
            }
            SSCardRule()
            SettingsDetailSwitchRow(
                title: "Allow control from Feishu",
                subtitle: "Messages from you and granted collaborators start agents and type into terminals.",
                isOn: Binding(get: { config?.bridgeBool("allow_inbound_control", default: true) ?? true },
                              set: { value in Task { await store.setFeishuBridge("allow_inbound_control", value) } }),
                identifier: "fugue-feishu-allow-inbound-control", disabled: store.busy.contains(.feishu))
            SSCardRule()
            SettingsDetailRow(title: "Owner",
                              subtitle: "Set when you first message the bot. Only the owner and granted collaborators can control agents from Feishu.") {
                HStack(spacing: 6) {
                    let owner = config?.ownerOpenID ?? ""
                    Text(owner.isEmpty ? SL("Not paired yet") : owner)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("fugue-feishu-owner")
                    if !owner.isEmpty {
                        Button(SL("Forget")) { Task { await store.patchFeishu(["owner_open_id": ""]) } }
                            .controlSize(.small)
                    }
                }
            }
        }
        .accessibilityIdentifier("fugue-feishu-server-only")
    }
}

/// The one-scan bot registration: the server starts the device flow, this shows its link as a QR
/// code and polls until the bot is created; the server stores it (`apply`).
@MainActor
final class FeishuRegistrationModel: ObservableObject {
    enum Phase: Equatable { case idle, starting, showing(String), completed, failed(String) }
    @Published var phase: Phase = .idle
    /// The line under the QR code while it waits for the scan (`FeishuLarkSwitch`).
    @Published var hint: String?
    private var task: Task<Void, Never>?

    var isFinished: Bool { if case .completed = phase { return true }; if case .failed = phase { return true }; return false }

    func start(store: ServerSettingsStore, domain: String) {
        task?.cancel()
        phase = .starting
        hint = nil
        task = Task { [weak self] in
            do {
                let begun = try await store.beginFeishuRegistration(domain: domain)
                self?.phase = .showing(begun.url)
                var interval = max(1, begun.interval)
                var lark = FeishuLarkSwitch()
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                    let reply = try await store.pollFeishuRegistration(id: begun.id)
                    if let hint = lark.hint(status: reply.status, brand: reply.brand) { self?.hint = hint }
                    switch reply.status {
                    case "pending": continue
                    case "slow_down": interval += 5
                    case "completed": self?.phase = .completed; return
                    default: self?.phase = .failed(reply.message ?? SL("Registration failed.")); return
                    }
                }
            } catch is CancellationError {
            } catch {
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        phase = .idle
        hint = nil
    }

    deinit { task?.cancel() }
}

/// The Terminal's hint under a registration QR code: the first poll that still waits for the
/// scan and names a Lark tenant says the flow moved to Lark's accounts service (the server polls
/// there from then on). A `slow_down` answer that names it moves on without a word.
struct FeishuLarkSwitch {
    private(set) var switched = false

    /// The hint to show after a poll answered `status` for a tenant of `brand`; nil: none new.
    mutating func hint(status: String, brand: String?) -> String? {
        guard !switched, brand?.lowercased() == "lark", status == "pending" || status == "slow_down" else { return nil }
        switched = true
        return status == "pending" ? SL("Switched to Lark international domain…") : nil
    }
}
