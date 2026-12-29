import AppKit
import FugueServerSettingsKit
import SwiftUI

/// How the Terminal hosts the shared server settings pages (FugueServerSettingsKit's Integrations,
/// Scheduled Tasks and Remote Hosts) in its Settings window (`TerminalHostedServerSettingsPage`):
/// without the rows only Fugue Agents and the menu bar helper show, and with the Terminal's own
/// parts in the pages' slots: a host's connection (status dot and line, New Session, Disconnect,
/// Reconnect), New Session on a relay machine already added, the title template previews, the
/// Add Remote Host icon, the Add / Edit dialog in a panel of its own, and saving and removing a
/// host through `RemoteHostManager`, which holds the connections.
@MainActor
enum TerminalServerSettingsHosting {
    static func hosting(
        feishu coordinator: FeishuBridgeCoordinator?, hosts: RemoteHostManager? = nil, preferences: WorkspacePreferencesStore? = nil
    ) -> ServerSettingsHosting {
        let manager = hosts ?? .shared
        var hosting = ServerSettingsHosting()
        // Coding Agents: the label a tab takes on /clear or /new is a setting of this app's tabs.
        if let preferences {
            // Its strings are the Terminal's, not the shared pages'.
            hosting.codingAgentsAccessory = {
                AnyView(ResetTabNameOnSessionClearCard(preferencesStore: preferences).environment(\.settingsLocalizer, .terminal))
            }
        }
        hosting.agentTile = { agent, side in AnyView(AgentSettingsTile(agent: agent, side: side)) }
        // Feishu: Topic Routing, the groups this app's own bridge opens tabs' topics in.
        if let coordinator {
            hosting.feishuAccessory = { AnyView(TerminalTopicRoutingAccessory(coordinator: coordinator)) }
        }
        // Rows the Terminal has no place for: the server's Feishu card (Default agent, Allow
        // control from Feishu, Owner), a host's peer control, a question before Remove Host.
        hosting.showsFeishuServerRows = false
        hosting.showsHostPeerControl = false
        hosting.confirmsHostRemoval = false
        // The task editor's Cancel and the run history's Close are the system's buttons.
        hosting.sheetsUseCapsuleButtons = false

        hosting.hostRow.leading = { host in AnyView(HostConnectionDot(manager: manager, hostID: UUID(uuidString: host.id))) }
        hosting.hostRow.status = { host in AnyView(HostConnectionLine(manager: manager, hostID: UUID(uuidString: host.id))) }
        hosting.hostRow.actions = { host in AnyView(HostConnectionButtons(manager: manager, hostID: UUID(uuidString: host.id))) }
        hosting.hostRow.menuItems = { host in AnyView(HostConnectionMenuItems(manager: manager, hostID: UUID(uuidString: host.id))) }
        hosting.addedRelayMachineAccessory = { _, host in
            AnyView(Button(L("New Session")) {
                if let id = UUID(uuidString: host.id) { manager.createSessionOrReconnect(on: id) }
            }
            .controlSize(.small))
        }
        hosting.addHostIcon = { AnyView(FugueSymbolImage(name: FugueCustomSymbols.globeBadgePlus, size: 20, weight: .medium)) }
        hosting.presentHostEditor = { editor in AddRemoteHostWindowController.shared.present(editor) }
        // Web Shell › Relay › Configure in Remote Hosts… opens the page at its top.
        hosting.webShellRemoteHostsTarget = nil
        // The dialog saves through the manager, as the Terminal's always has: a new host is
        // connected to first and saved only when it answers, then a session is opened on it and
        // selected; an edited host reconnects when its address or token changed.
        hosting.saveHost = { submission in
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                let finish: @MainActor (Result<RemoteHostRecord, Error>) -> Void = { result in
                    switch result {
                    case .success: continuation.resume(returning: nil)
                    case .failure(let error): continuation.resume(returning: error.localizedDescription)
                    }
                }
                if let id = submission.hostID {
                    guard let hostID = UUID(uuidString: id) else {
                        continuation.resume(returning: RemoteHostParseError.hostNotFound.localizedDescription)
                        return
                    }
                    manager.updateHost(hostID: hostID, rawAddress: submission.address, token: submission.token, label: submission.name, completion: finish)
                } else {
                    manager.addAndConnect(rawAddress: submission.address, token: submission.token, label: submission.name, completion: finish)
                }
            }
        }
        hosting.removeHost = { host in
            if let id = UUID(uuidString: host.id) { manager.remove(hostID: id) }
        }

        if let coordinator {
            hosting.scheduleDefaultTitlePreview = { template, timeZone in
                AnyView(ScheduleDefaultTitlePreview(template: template, timeZone: timeZone))
            }
            hosting.scheduleTaskTitlePreview = { request in
                AnyView(ScheduleTaskTitlePreview(coordinator: coordinator, request: request))
            }
        }
        return hosting
    }

    /// An agent's tab tile.
    private struct AgentSettingsTile: View {
        let agent: String
        let side: CGFloat
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            if let program = TerminalPane.programName(forServerAgent: agent),
               let image = ProgramIconCatalog.tile(for: program, side: side + 2, dark: scheme == .dark) {
                Image(nsImage: image).frame(width: side, height: side)
            }
        }
    }

    // MARK: A configured host's connection

    private static func dotColor(_ state: RemoteHostConnectionState) -> Color {
        switch state {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .disconnected: return .secondary
        }
    }

    private struct HostConnectionDot: View {
        @ObservedObject var manager: RemoteHostManager
        let hostID: UUID?
        var body: some View {
            Circle()
                .fill(dotColor(hostID.map(manager.state(for:)) ?? .disconnected(nil)))
                .frame(width: 8, height: 8)
        }
    }

    private struct HostConnectionLine: View {
        @ObservedObject var manager: RemoteHostManager
        let hostID: UUID?
        var body: some View {
            let state = hostID.map(manager.state(for:)) ?? .disconnected(nil)
            Text(state.statusText)
                .font(.caption)
                .foregroundStyle(state.isConnected ? Color.secondary : dotColor(state))
                .lineLimit(1)
                .accessibilityIdentifier("fugue-remote-host-status-" + (hostID?.uuidString ?? ""))
        }
    }

    private struct HostConnectionButtons: View {
        @ObservedObject var manager: RemoteHostManager
        let hostID: UUID?
        var body: some View {
            if let hostID {
                if manager.state(for: hostID).isConnected {
                    Button(L("New Session")) { manager.createSession(on: hostID) }
                        .controlSize(.small)
                        .accessibilityIdentifier("fugue-remote-host-new-session-" + hostID.uuidString)
                    Button(L("Disconnect")) { manager.disconnect(hostID: hostID) }
                        .controlSize(.small)
                        .accessibilityIdentifier("fugue-remote-host-disconnect-" + hostID.uuidString)
                } else {
                    Button(L("Reconnect")) { manager.reconnect(hostID: hostID) }
                        .controlSize(.small)
                        .accessibilityIdentifier("fugue-remote-host-reconnect-" + hostID.uuidString)
                }
            }
        }
    }

    private struct HostConnectionMenuItems: View {
        @ObservedObject var manager: RemoteHostManager
        let hostID: UUID?
        var body: some View {
            if let hostID {
                if manager.state(for: hostID).isConnected {
                    Button { manager.createSession(on: hostID) } label: {
                        Label(L("New Session"), systemImage: "rectangle.stack.badge.plus")
                    }
                    Button { manager.disconnect(hostID: hostID) } label: {
                        Label(L("Disconnect"), systemImage: "bolt.slash")
                    }
                } else {
                    Button { manager.reconnect(hostID: hostID) } label: {
                        Label(L("Reconnect"), systemImage: "arrow.clockwise")
                    }
                }
            }
        }
    }

    // MARK: Title template previews (as `FeishuScheduleSettingsView` and its task form draw them)

    private struct ScheduleDefaultTitlePreview: View {
        let template: String
        let timeZone: String

        var body: some View {
            let zone = timeZone.trimmingCharacters(in: .whitespacesAndNewlines)
            switch FeishuScheduleDisplayHelpers.defaultTitleTemplatePreview(rawTemplate: template, defaultTimeZoneID: zone.isEmpty ? nil : zone) {
            case .preview(let text, _):
                Text(L(format: "Preview: %@", text))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityIdentifier("fugue-schedule-defaults-title-preview")
            case .error(let error):
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-schedule-defaults-title-error")
            }
        }
    }

    private struct ScheduleTaskTitlePreview: View {
        @ObservedObject var coordinator: FeishuBridgeCoordinator
        let request: ScheduleTitlePreviewRequest

        private var result: FeishuScheduleTitlePreviewResult {
            var draft = FeishuScheduleFormDraft.newTask()
            draft.triggerKind = FeishuScheduleFormDraft.TriggerKind(rawValue: request.triggerKind) ?? .cron
            draft.triggerExpression = request.triggerExpression
            draft.timeZoneIDText = request.timeZone
            let defaultZone = coordinator.preferences.scheduleDefaultTimeZone
            let agent = FeishuLauncherAgent(rawValue: request.agent) ?? .claude
            return FeishuScheduleDisplayHelpers.titleTemplatePreview(
                rawTemplate: request.titleTemplate,
                defaultTemplate: coordinator.preferences.scheduleDefaultTitleTemplate,
                taskName: request.name,
                prompt: request.prompt,
                trigger: try? draft.buildTrigger(defaultTimeZoneID: defaultZone),
                calendarID: draft.triggerKind == .once ? nil : request.calendarID,
                calendarDayType: FeishuCalendarDayType(rawValue: request.calendarDayType) ?? .workday,
                agentName: agent.displayName,
                nextRunNumber: request.taskID.map { coordinator.scheduleEngine.nextDispatchedRunNumber(for: $0) } ?? 1,
                defaultTimeZoneID: defaultZone,
                localFileURL: coordinator.scheduleEngine.calendarFileURL,
                autoFileURL: coordinator.scheduleEngine.autoCalendarFileURL,
                referenceDate: coordinator.scheduleEngine.now()
            )
        }

        var body: some View {
            switch result {
            case .preview(let rendered, _):
                Text(L(format: "Next title preview: %@", rendered))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityIdentifier("fugue-schedule-form-title-preview")
            case .error(let error):
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-schedule-form-title-error")
            }
        }
    }
}

/// Integrations › Feishu › Topic Routing in the shared page's slot. The card shows and changes
/// the routes of whoever opens the topics: this app's own bridge, or a fugue-server that keeps
/// them (`feishu_routes.v1`). With a server that streams the topics and keeps no routes the card
/// is left out instead of offering routes that would change nothing.
private struct TerminalTopicRoutingAccessory: View {
    @ObservedObject var coordinator: FeishuBridgeCoordinator

    private var shows: Bool {
        #if DEBUG
        // The debug harness's preview shows the card whatever streams the topics.
        if coordinator.debugTopicRoutingPreviewActive { return true }
        #endif
        return coordinator.topicRoutingAvailable
    }

    var body: some View {
        if shows {
            FeishuTopicRoutingSettingsCard(coordinator: coordinator)
                .padding(.top, 4)
                .environment(\.settingsLocalizer, .terminal)
        }
    }
}
