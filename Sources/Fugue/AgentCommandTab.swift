import FugueCodingAgents
import FugueRPCWire
import FugueServerSettingsKit
import SwiftUI

/// The registered command an agent runs on, or was to run on (a block's `agent_command`).
struct ServerAgentCommandDTO: Codable, Equatable, Sendable {
    var id: String
    var name: String
    /// `starting`, `running` or `failed`.
    var state: String
    /// The agent it starts; nil for one the user started by hand, whose program says so.
    var agent: String? = nil
    var code: String? = nil
    var details: AgentCommandDetails? = nil
    /// The conversation it did not reopen, and the mode that was to run in.
    var resume_id: String? = nil
    var permission_mode: String? = nil

    var failed: Bool { state == "failed" }

    /// Asks for the same again in terminal `blockID`: answered at once, what comes of it is in the
    /// block's `agent_command`.
    func retryParams(blockID: String) -> [String: Any] {
        var params: [String: Any] = ["command_id": id, "wait": false, "target": ["kind": "block", "block_id": blockID]]
        if let resume_id { params["resume_id"] = resume_id }
        if let permission_mode { params["permission_mode"] = permission_mode }
        return params
    }
}

extension ServerAgentCommandDTO {
    /// The conversation it did not reopen, as a pane's record keeps one.
    var savedAgent: SessionRestoreSnapshot.Agent? {
        guard let agent, let resume_id else { return nil }
        return .init(agent: agent, sessionID: resume_id, skipPermissions: permission_mode == "bypass" ? true : nil)
    }

    /// The same for one that had no conversation yet.
    var savedFreshAgent: SessionRestoreSnapshot.FreshAgent? {
        guard let agent, resume_id == nil else { return nil }
        return .init(agent: agent, skipPermissions: permission_mode == "bypass" ? true : nil)
    }
}

extension ServerAgentCommandDTO: ServerJSONReadable {
    init?(serverJSON value: FugueJSONValue) {
        var id: String?, name: String?, state: String?, agent: String?, code: String?, resumeID: String?, mode: String?
        var details: AgentCommandDetails?
        var fields = value.fields
        while let (key, field) = fields.next() {
            switch key {
            case "id": id = field.string; if id == nil { return nil }
            case "name": name = field.string; if name == nil { return nil }
            case "state": state = field.string; if state == nil { return nil }
            case "agent": guard let read = field.optionalString else { return nil }; agent = read
            case "code": guard let read = field.optionalString else { return nil }; code = read
            case "resume_id": guard let read = field.optionalString else { return nil }; resumeID = read
            case "permission_mode": guard let read = field.optionalString else { return nil }; mode = read
            case "details" where !field.isNull:
                var read = AgentCommandDetails()
                var parts = field.fields
                while let (part, word) = parts.next() {
                    switch part {
                    case "word": guard let said = word.optionalString else { return nil }; read.word = said
                    case "registered": guard let said = word.optionalString else { return nil }; read.registered = said
                    case "found": guard let said = word.optionalString else { return nil }; read.found = said
                    default: break
                    }
                }
                if parts.failed { return nil }
                details = read
            default: break
            }
        }
        guard !fields.failed, let id, let name, let state else { return nil }
        self.init(id: id, name: name, state: state, agent: agent, code: code, details: details, resume_id: resumeID, permission_mode: mode)
    }
}

/// What a tab or a pane's header says: its name, and dimmer after it what else there is to say.
struct PaneCaption: Equatable {
    var title: String
    var detail: String
}

extension TerminalPane {
    /// A tab's caption. On a registered command its name comes first and the tab's label or the
    /// conversation's title after it; any other tab is named as it always was.
    func tabCaption(label: String?, showsPath: Bool) -> PaneCaption {
        guard let agentCommand else { return PaneCaption(title: label ?? title, detail: showsPath ? titlePath : "") }
        return PaneCaption(title: agentCommand.name, detail: agentCommandFailureNote ?? label ?? conversationTitle ?? displayPath)
    }

    /// The same in an Activity row, which has no room for a path.
    func activityCaption(label: String?) -> PaneCaption {
        guard let agentCommand else { return PaneCaption(title: label ?? title, detail: "") }
        return PaneCaption(title: agentCommand.name, detail: label ?? conversationTitle ?? "")
    }

    /// The pane's own header: the command's name and the folder.
    var headerCaption: PaneCaption {
        guard let agentCommand else { return PaneCaption(title: displayTitle, detail: titlePath) }
        let detail = agentCommandFailureNote ?? [label ?? "", displayPath].filter { !$0.isEmpty }.joined(separator: " · ")
        return PaneCaption(title: agentCommand.name, detail: detail)
    }

    private var agentCommandFailureNote: String? {
        guard let agentCommand, agentCommand.failed else { return nil }
        return L(agentCommand.resume_id == nil ? "Not started" : "Not reopened")
    }

    /// The conversation's title, when it has one: not the program's own name.
    private var conversationTitle: String? {
        title == ProgramIconCatalog.displayName(for: programName) || title == ProgramIconCatalog.displayName(for: tileProgramName) ? nil : title
    }

    /// The program whose icon the tab shows: a registered command's agent also before it is there,
    /// and when it did not start.
    var tileProgramName: String {
        guard let agent = agentCommand?.agent, CodingAgent.parse(programName) == nil,
              let kind = CodingAgent(rawValue: agent) else { return programName }
        return kind.descriptor.singleTokenNames.first ?? programName
    }
}

/// The notice of the pane in front, else the others'. It follows the pane, which the workspace does
/// not publish the changes of.
struct AgentCommandNoticeHost<Others: View>: View {
    @ObservedObject var pane: TerminalPane
    let model: WorkspaceModel
    let dark: Bool
    let isTop: Bool
    let restoreFocus: () -> Void
    @ViewBuilder let others: () -> Others

    var body: some View {
        if AgentCommandNoticeView.shown(in: pane) != nil {
            AgentCommandNoticeView(
                pane: pane,
                dark: dark,
                isTop: isTop,
                openSettings: model.isRemoteSession ? nil : { model.openAgentCommandSettings() },
                restoreFocus: restoreFocus
            )
        } else {
            others()
        }
    }
}

/// "Could not reopen the claude-work session": in the notices' corner while the tab whose agent
/// did not start is shown, with another try and the way to Settings.
struct AgentCommandNoticeView: View {
    @ObservedObject var pane: TerminalPane
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    let dark: Bool
    var isTop = false
    /// nil for a terminal of a remote host: its commands are registered there.
    let openSettings: (() -> Void)?
    let restoreFocus: () -> Void

    private var theme: TerminalTheme { TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance) }

    var body: some View {
        Group {
            if let command = Self.shown(in: pane) {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 18))
                        .foregroundStyle(dark ? Color(nsColor: .systemRed) : Color(red: 198 / 255, green: 36 / 255, blue: 44 / 255))
                        .padding(.leading, 6)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.title(command)).font(.system(size: 12, weight: .medium))
                        Text(Self.message(command))
                            .font(.system(size: 11))
                            .foregroundStyle(theme.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: 300, alignment: .leading)
                    noticeButton(L("Try Once More"), prominent: true) {
                        pane.retryAgentCommand()
                        restoreFocus()
                    }
                    if let openSettings { noticeButton(L("Open Settings…"), prominent: false, action: openSettings) }
                    ChromeButton("xmark", "Dismiss notice (⇧⌘.)", size: 11, tip: ShortcutTip("Dismiss Notice", shortcut: "⇧⌘.")) {
                        pane.agentCommandNoticeDismissed = true
                        restoreFocus()
                    }
                }
                .padding(12)
                .foregroundStyle(theme.foreground)
                .background(theme.raisedSurface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(theme.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
                .frame(maxWidth: 640, alignment: .trailing)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workspace-agent-command-notice")
                .transition(.opacity.combined(with: .move(edge: isTop ? .top : .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.92), value: Self.shown(in: pane))
    }

    /// The command the notice is about; nil when the pane has none to tell of.
    static func shown(in pane: TerminalPane) -> ServerAgentCommandDTO? {
        guard !pane.agentCommandNoticeDismissed, let command = pane.agentCommand, command.failed else { return nil }
        return command
    }

    static func title(_ command: ServerAgentCommandDTO) -> String {
        L(format: command.resume_id == nil ? "%@ did not start" : "Could not reopen the %@ session", command.name)
    }

    /// Why, and what to do about it.
    static func message(_ command: ServerAgentCommandDTO) -> String {
        TerminalServerSettings.followLanguage()
        let problem = AgentCommandProblem(code: command.code, details: command.details) ?? AgentCommandProblem(kind: .didNotStart)
        let sentences = [problem.reason, command.resume_id == nil ? "" : L("The conversation is still there."), problem.advice]
        return sentences.filter { !$0.isEmpty }.joined(separator: Localization.shared.usesChinese ? "" : " ")
    }

    private func noticeButton(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: prominent ? .medium : .regular))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(prominent ? theme.accentSolid.opacity(0.18) : Color.primary.opacity(0.055), in: Capsule())
            .fixedSize()
    }
}

extension TerminalPane {
    /// Asks the pane's server to start the command again; its `agent_command` says how that went.
    func retryAgentCommand() {
        guard let agentCommand, agentCommand.failed, let client = serverClient, let blockID = serverBlockID else { return }
        nonisolated(unsafe) let params = agentCommand.retryParams(blockID: blockID)
        DispatchQueue.global(qos: .userInitiated).async {
            _ = try? client.callRaw(method: "agent.launch", params: params, timeout: 10)
        }
    }
}

extension WorkspaceModel {
    /// The pane in front whose agent did not start, while its notice is open.
    var agentCommandNoticePane: TerminalPane? {
        guard let pane = currentTab.flatMap({ panes[$0.focused] }), AgentCommandNoticeView.shown(in: pane) != nil else { return nil }
        return pane
    }

    /// Settings › Integrations › Agent Commands.
    func openAgentCommandSettings() {
        pendingSettingsPage = .integrations
        pendingSettingsTarget = SettingsNavigation.agentCommandsTarget
        showSettings = true
    }
}
