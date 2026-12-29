import FugueSettingsUI
import SwiftUI

/// Integrations › Agent Commands: the commands the user registered for coding agents, an alias or a
/// script of their own that starts one on another account, provider or settings
/// (`agent.commands.*`). Registering is all by hand and takes effect when it is saved: nothing is
/// looked for, suggested or confirmed. A check runs only when it is asked for, and changes nothing
/// but an empty config folder.
struct AgentCommandsPage: View {
    @ObservedObject var store: ServerSettingsStore
    @State private var editing: AgentCommandEditorModel?
    @State private var removing: AgentCommandDTO?
    /// The command whose last check is shown whole; closed again when the page is left.
    @State private var opened: String?

    var body: some View {
        Group {
            if !store.supports(ServerSettingsFeature.agentCommands) {
                SSCard { SSCardRow { Text(SL("This Fugue Server does not keep agent commands. Update it to register them here.")).ssDetail() } }
            } else if store.agentCommands.isEmpty {
                SSCard {
                    SSCardRow(vertical: 14) {
                        HStack(spacing: 16) {
                            Text(SL("Register your own alias or script for a coding agent, to choose it for new sessions and reopen its sessions with it."))
                                .ssDetail()
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Button(SL("Add Command…")) { editing = AgentCommandEditorModel() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("fugue-agent-command-add")
                        }
                    }
                }
                SSErrorText(text: store.errors[.agentCommands])
            } else {
                SSCardSection(title: "Registered", accessory: {
                    Button(SL("Add Command…")) { editing = AgentCommandEditorModel() }
                        .accessibilityIdentifier("fugue-agent-command-add")
                }, content: {
                    SSCard {
                        ForEach(store.agentCommands) { item in
                            if item.id != store.agentCommands.first?.id { SSCardRule() }
                            AgentCommandRow(
                                item: item, check: store.agentCommandChecks[item.id],
                                checking: store.checkingAgentCommands.contains(item.id), opened: opened == item.id,
                                onCheck: {
                                    Task {
                                        await store.checkAgentCommand(item)
                                        opened = item.id
                                    }
                                },
                                onClose: { opened = nil },
                                onEdit: { editing = AgentCommandEditorModel(item) },
                                onRemove: { removing = item })
                        }
                    }
                    Text(SL("The usual commands, such as claude, codex and agy, need no registering: Fugue knows them."))
                        .ssFootnote().padding(.horizontal, 10)
                    SSErrorText(text: store.errors[.agentCommands])
                })
            }
        }
        .id("agent-commands")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-agent-commands-page")
        .sheet(item: $editing) { model in
            AgentCommandEditorSheet(model: model, store: store) { editing = nil }
                .settingsInputsWithoutFocusRing()
        }
        .alert(SL(format: "Remove %@?", removing?.display_name ?? ""),
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { item in
            Button(SL("Cancel"), role: .cancel) { removing = nil }
                .accessibilityIdentifier("fugue-agent-command-remove-cancel")
            Button(SL("Remove"), role: .destructive) {
                Task { await store.removeAgentCommand(id: item.id) }
                removing = nil
            }
            .accessibilityIdentifier("fugue-agent-command-remove-confirm")
        } message: { _ in
            Text(SL("Only the entry is removed, not the command. Sessions started with it are not reopened by themselves after a restart."))
        }
    }
}

/// An agent's tile as the host app's tabs show it, with the mark of the command's name.
struct AgentCommandTile: View {
    let agent: String
    var side: CGFloat = 20
    var name: String?
    @Environment(\.serverSettingsHosting) private var hosting
    @Environment(\.settingsInk) private var ink

    var body: some View {
        Group {
            if let tile = hosting.agentTile {
                tile(agent, side)
            } else {
                RoundedRectangle(cornerRadius: side * 0.24, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .overlay {
                        if let logo = SettingsAgentLogos.image(agent: agent) {
                            Image(nsImage: logo).renderingMode(.template).resizable().scaledToFit()
                                .frame(width: side * 0.66, height: side * 0.66)
                        }
                    }
            }
        }
        .frame(width: side, height: side)
        .commandMark(name, tile: side, ink: .primary, paper: ink.background ?? Color(nsColor: .windowBackgroundColor))
        .accessibilityHidden(true)
    }
}

/// A registered command on one line; a second one says what its last check found wrong.
private struct AgentCommandRow: View {
    let item: AgentCommandDTO
    let check: AgentCommandCheckDTO?
    let checking: Bool
    let opened: Bool
    let onCheck: () -> Void
    let onClose: () -> Void
    let onEdit: () -> Void
    let onRemove: () -> Void

    private var finding: AgentCommandFinding? { check?.finding(agent: item.agent, configDir: item.config_dir) }

    var body: some View {
        SSCardRow(vertical: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    AgentCommandTile(agent: item.agent, name: item.display_name)
                    // An overlong name fades at its end.
                    Text(verbatim: item.display_name).font(.system(size: 13, weight: .medium)).lineLimit(1).hidden()
                        .overlay(alignment: .leading) {
                            Text(verbatim: item.display_name).font(.system(size: 13, weight: .medium)).fixedSize()
                        }
                        .padding(.trailing, 14)
                        .clipped()
                        .mask {
                            HStack(spacing: 0) {
                                Rectangle()
                                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 14)
                            }
                        }
                        .padding(.trailing, -8)
                        .help(item.display_name)
                        .accessibilityElement()
                        .accessibilityLabel(item.display_name)
                        .accessibilityIdentifier("fugue-agent-command-name-" + item.id)
                        .layoutPriority(-1)
                    SettingsBadge(AgentsPage.agentName(item.agent), tone: .neutral)
                    if let finding, let badge = Self.badge(finding) {
                        SettingsBadge(SL(badge.text), tone: badge.tone)
                            .accessibilityIdentifier("fugue-agent-command-status-" + item.id)
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: 5) {
                        Button(action: onCheck) {
                            // The button keeps its width while it checks.
                            Text(SL("Check")).opacity(checking ? 0 : 1)
                                .overlay { if checking { ProgressView().controlSize(.mini) } }
                        }
                        .disabled(checking)
                        .accessibilityLabel(SL(checking ? "Checking…" : "Check"))
                        .accessibilityIdentifier("fugue-agent-command-check-" + item.id)
                        Button(SL("Edit…"), action: onEdit)
                            .accessibilityIdentifier("fugue-agent-command-edit-" + item.id)
                        Button(action: onRemove) { Text(SL("Remove")).foregroundStyle(.red) }
                            .accessibilityIdentifier("fugue-agent-command-remove-" + item.id)
                    }
                    .buttonStyle(SettingsCapsuleButtonStyle(compact: true))
                    .fixedSize()
                }
                if let check, let finding, !checking {
                    Group {
                        if opened {
                            AgentCommandFindingBox(check: check, finding: finding, agent: item.agent, configDir: item.config_dir,
                                                   word: item.commandWord, saved: true, onClose: onClose)
                                .padding(.top, 5)
                        } else if let reason = Self.reason(finding, check: check, item: item) {
                            Text(reason).ssDetail().fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("fugue-agent-command-reason-" + item.id)
                        }
                    }
                    .padding(.leading, 28)
                }
            }
        }
    }

    static func badge(_ finding: AgentCommandFinding) -> (text: String, tone: SettingsBadge.Tone)? {
        switch finding {
        case .usable, .unknownAgent: return ("Works", .positive)
        case .missing: return ("Not found", .critical)
        case .didNotStart: return ("Did not start", .critical)
        case .otherFolder: return ("Other folder", .warning)
        case .otherAgent: return ("Other agent", .warning)
        case .folderUnreadable: return ("Folder unread", .warning)
        }
    }

    /// What is wrong, on one line; nil when nothing is.
    static func reason(_ finding: AgentCommandFinding, check: AgentCommandCheckDTO, item: AgentCommandDTO) -> String? {
        switch finding {
        case .usable, .unknownAgent: return nil
        case .missing: return SL(format: "Command not found: %@. It may have been renamed or deleted.", item.commandWord)
        case .didNotStart: return SL("The command ended before its agent had started. Run it in a terminal to see why.")
        case .otherFolder:
            return SL(format: "%@ is registered, %@ was found. It is not started while they differ.", item.config_dir ?? "", check.config_dir ?? "")
        case .otherAgent:
            return SL(format: "%@ is registered, the check found %@.", AgentsPage.agentName(item.agent), AgentsPage.agentName(check.agent ?? ""))
        case .folderUnreadable: return SL("Its config folder could not be read. Fugue does not start it while a folder is registered.")
        }
    }
}

extension AgentCommandDTO {
    /// The command's own name, for a sentence about it.
    var commandWord: String { AgentCommandEditorModel.word(of: command) }
}

/// A check's whole answer: what it comes to, then the agent, version, folder and models.
struct AgentCommandFindingBox: View {
    let check: AgentCommandCheckDTO
    let finding: AgentCommandFinding
    /// What is registered or filled in.
    let agent: String?
    let configDir: String?
    let word: String
    /// Of a registered command, not of one in the form.
    let saved: Bool
    var onClose: (() -> Void)?

    private var headline: (text: String, symbol: String, color: Color) {
        let warning = "exclamationmark.triangle"
        switch finding {
        case .usable: return (SL("It can be used"), "checkmark", .green)
        case .unknownAgent: return (SL("It runs, but does not say which agent it is"), warning, .orange)
        case .missing: return (SL(format: "Command not found: %@", check.details?.word ?? word), warning, .red)
        case .didNotStart: return (SL("It ended before its agent had started"), warning, .red)
        case .otherFolder:
            return (SL(saved ? "The config folder is not the registered one" : "The config folder is not the one filled in"), warning, .orange)
        case .otherAgent:
            let names = [agent ?? "", check.agent ?? ""].map(AgentsPage.agentName)
            return (SL(format: saved ? "%@ is registered, the check found %@" : "You chose %@, the check found %@", names[0], names[1]), warning, .orange)
        case .folderUnreadable: return (SL("Its config folder could not be read"), warning, .orange)
        }
    }

    private var explanation: String? {
        switch finding {
        case .usable, .otherAgent: return nil
        case .unknownAgent:
            return agent.map { SL(format: "Fugue goes by your choice, %@.", AgentsPage.agentName($0)) } ?? SL("Choose one above.")
        case .missing:
            return SL(saved ? "It may have been renamed or deleted. Enter its present name, then check again."
                : "Check the spelling, and whether a new terminal knows it. You can save it as it is.")
        case .didNotStart:
            return SL(saved ? "Run the command in a terminal to see why, then try again." : "Run it in a terminal to see why. You can save it as it is.")
        case .otherFolder:
            return SL(format: saved
                ? "%@ is registered, the check found %@. Fugue does not start it while they differ. Correct the command or the folder."
                : "%@ is filled in, the check found %@. Fugue does not start it while they differ. Correct the command or the folder.",
                configDir ?? "", check.config_dir ?? "")
        case .folderUnreadable: return SL("Fugue does not start it while a folder is filled in. Leave the folder empty to start it unchecked.")
        }
    }

    private var facts: [(label: String, value: String, mono: Bool)] {
        guard finding != .missing, finding != .didNotStart else { return [] }
        let models = check.models.map { SL(format: "%d models", $0) }
            ?? SL(check.agent == nil && agent == nil ? "Listed once an agent is chosen" : "None found")
        return [
            (SL("Agent"), check.agent.map(AgentsPage.agentName) ?? SL("Not recognized"), false),
            (SL("Version"), check.version ?? SL("Not read"), false),
            (SL("Config Folder"), check.config_dir ?? SL("Not read"), check.config_dir != nil),
            (SL("Models"), models, false),
        ]
    }

    var body: some View {
        let headline = headline
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label(headline.text, systemImage: headline.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(headline.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-agent-command-finding")
                Spacer(minLength: 8)
                if let onClose {
                    Button(SL("Hide"), action: onClose)
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.tint)
                        .accessibilityIdentifier("fugue-agent-command-finding-close")
                }
            }
            if let explanation {
                Text(explanation).ssDetail().fixedSize(horizontal: false, vertical: true)
            }
            let facts = facts
            if !facts.isEmpty {
                Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 6) {
                    ForEach(0..<2) { row in
                        GridRow {
                            ForEach(0..<2) { column in
                                let fact = facts[row * 2 + column]
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(fact.label).ssDetail()
                                    Text(verbatim: fact.value)
                                        .font(.system(size: fact.mono ? 10.5 : 11, design: fact.mono ? .monospaced : .default))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// What the Add / Edit Command form holds.
@MainActor
final class AgentCommandEditorModel: ObservableObject, Identifiable {
    let editing: AgentCommandDTO?
    @Published var command: String {
        didSet {
            guard command != oldValue else { return }
            // The answer, and a folder it filled in, were another command's.
            check = nil
            if configDirRead {
                configDirRead = false
                configDir = ""
            }
        }
    }
    @Published var name: String
    @Published var agent: String?
    @Published var configDir: String
    /// The folder is the one a check read, not one the user typed.
    @Published var configDirRead: Bool
    @Published var check: AgentCommandCheckDTO?
    @Published var checking = false
    @Published var saving = false
    @Published var problem: String?

    init(_ item: AgentCommandDTO? = nil) {
        editing = item
        command = item?.command ?? ""
        name = item?.name ?? ""
        agent = item?.agent
        configDir = item?.config_dir ?? ""
        configDirRead = item?.config_dir_read == true
    }

    var trimmedCommand: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Another entry has this command already.
    func isDuplicate(in list: [AgentCommandDTO]) -> Bool {
        list.contains { $0.id != editing?.id && $0.command == trimmedCommand }
    }

    func canSave(in list: [AgentCommandDTO]) -> Bool {
        !trimmedCommand.isEmpty && agent != nil && !isDuplicate(in: list) && !checking && !saving
    }

    var finding: AgentCommandFinding? { check?.finding(agent: agent, configDir: configDir) }

    /// The word that names what `command` runs: the first after the variables it sets.
    nonisolated static func word(of command: String) -> String {
        let words = command.split(whereSeparator: \.isWhitespace).map(String.init)
        let assignment = #"^[A-Za-z_][A-Za-z0-9_]*="#
        return words.first { $0.range(of: assignment, options: .regularExpression) == nil } ?? command
    }

    func runCheck(_ store: ServerSettingsStore) async {
        guard !checking, !trimmedCommand.isEmpty else { return }
        checking = true
        problem = nil
        defer { checking = false }
        let asked = command
        do {
            let found = try await store.checkAgentCommand(command: trimmedCommand, agent: agent, configDir: configDir)
            guard command == asked else { return }
            check = found
            if configDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let folder = found.config_dir {
                configDir = folder
                configDirRead = true
            }
        } catch {
            problem = AgentCommandProblem(errorMessage: error.localizedDescription)?.reason ?? error.localizedDescription
        }
    }

    /// Saves what is filled in; true when it was taken.
    func save(_ store: ServerSettingsStore) async -> Bool {
        guard let agent, canSave(in: store.agentCommands) else { return false }
        saving = true
        problem = nil
        defer { saving = false }
        problem = await store.saveAgentCommand(
            id: editing?.id, command: trimmedCommand, name: name.trimmingCharacters(in: .whitespacesAndNewlines), agent: agent,
            configDir: configDir.trimmingCharacters(in: .whitespacesAndNewlines), configDirRead: configDirRead)
        guard problem == nil else { return false }
        // The check in the form is the entry's now; an older one was of the entry before the edit.
        if let id = editing?.id ?? store.agentCommands.first(where: { $0.command == trimmedCommand })?.id {
            store.agentCommandChecks[id] = check
        }
        return true
    }
}

struct AgentCommandEditorSheet: View {
    @ObservedObject var model: AgentCommandEditorModel
    @ObservedObject var store: ServerSettingsStore
    let done: () -> Void
    @FocusState private var commandFocused: Bool

    static let agents = ["claude", "codex", "traex", "agy", "cursor"]
    private static let labelWidth: CGFloat = 86

    private var folderPlaceholder: String {
        switch model.agent {
        case "codex": return "~/.codex-work"
        case "traex": return "~/.trae-work"
        case "agy": return "~/.gemini-work"
        case "cursor": return "~/.cursor-work"
        default: return "~/.claude-work"
        }
    }

    /// Whether the folder makes a difference for the agent chosen.
    private var folderIsCompared: Bool {
        model.agent.map { store.agentsWithCheckedConfigDir.contains($0) } ?? true
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsSheetHeader(symbol: model.editing == nil ? "plus" : "pencil",
                                title: SL(model.editing == nil ? "Add Command" : "Edit Command"))
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                SSCard {
                    VStack(alignment: .leading, spacing: 10) {
                        commandRow
                        SettingsFormRow(label: "Display Name", labelWidth: Self.labelWidth) {
                            TextField("", text: $model.name, prompt: Text(verbatim: model.trimmedCommand.isEmpty ? SL("Same as the command") : model.trimmedCommand))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12))
                                .accessibilityLabel(SL("Display Name"))
                                .accessibilityIdentifier("fugue-agent-command-form-name")
                        }
                        SettingsFormRow(label: "Agent", labelWidth: Self.labelWidth) { agentMenu }
                        folderRow
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
                }
                if let check = model.check, let finding = model.finding {
                    AgentCommandFindingBox(check: check, finding: finding, agent: model.agent, configDir: model.configDir,
                                           word: AgentCommandEditorModel.word(of: model.trimmedCommand), saved: false)
                }
                SSErrorText(text: model.problem)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            Divider()
            HStack(spacing: 8) {
                Button { Task { await model.runCheck(store) } } label: {
                    HStack(spacing: 6) {
                        if model.checking { ProgressView().controlSize(.mini) }
                        Text(SL(model.checking ? "Checking…" : "Check"))
                    }
                }
                .buttonStyle(SettingsCapsuleButtonStyle())
                .disabled(model.checking || model.trimmedCommand.isEmpty)
                .accessibilityIdentifier("fugue-agent-command-form-check")
                Spacer()
                Button(SL("Cancel"), action: done)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("fugue-agent-command-form-cancel")
                Button(SL("Save")) { Task { if await model.save(store) { done() } } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canSave(in: store.agentCommands))
                    .accessibilityIdentifier("fugue-agent-command-form-save")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .font(.system(size: 13))
        .frame(width: 500)
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
        .onAppear { commandFocused = true }
    }

    private var commandRow: some View {
        SettingsFormRow(label: "Command", labelWidth: Self.labelWidth, alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("", text: $model.command, prompt: Text(verbatim: "claude-work --profile team"))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                    .autocorrectionDisabled()
                    .focused($commandFocused)
                    .accessibilityLabel(SL("Command"))
                    .accessibilityIdentifier("fugue-agent-command-form-command")
                if model.isDuplicate(in: store.agentCommands) {
                    note(SL("This command is already registered."), warning: true)
                }
            }
        }
    }

    private var agentMenu: some View {
        Menu {
            ForEach(Self.agents, id: \.self) { id in
                Button { model.agent = id } label: {
                    if model.agent == id { Label(AgentsPage.agentName(id), systemImage: "checkmark") } else { Text(verbatim: AgentsPage.agentName(id)) }
                }
            }
        } label: {
            HStack(spacing: 8) {
                if let agent = model.agent {
                    AgentCommandTile(agent: agent, side: 15)
                    Text(verbatim: AgentsPage.agentName(agent))
                } else {
                    Text(SL("Choose…")).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .padding(.leading, 8)
            .padding(.trailing, 7)
            .frame(height: 24)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(SL("Agent"))
        .accessibilityValue(model.agent.map(AgentsPage.agentName) ?? SL("Choose…"))
        .accessibilityIdentifier("fugue-agent-command-form-agent")
    }

    private var folderRow: some View {
        SettingsFormRow(label: "Config Folder", labelWidth: Self.labelWidth, alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                TextField("", text: Binding(get: { model.configDir }, set: { typed in
                    guard typed != model.configDir else { return }
                    model.configDir = typed
                    model.configDirRead = false
                }), prompt: Text(verbatim: folderPlaceholder))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                    .autocorrectionDisabled()
                    .accessibilityLabel(SL("Config Folder"))
                    .accessibilityIdentifier("fugue-agent-command-form-config-dir")
                if !folderIsCompared {
                    note(SL("Fugue cannot read this agent's config folder yet, so it does not compare it."))
                } else {
                    if model.finding == .otherFolder, let read = model.check?.config_dir {
                        HStack(spacing: 4) {
                            note(SL("Differs from what the check read."), warning: true)
                            Button(SL("Use What Was Read")) {
                                model.configDir = read
                                model.configDirRead = true
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(.tint)
                            .accessibilityIdentifier("fugue-agent-command-form-use-read")
                        }
                    } else {
                        note(SL(model.configDirRead ? "Read by the check" : "Optional. While it is empty, a check fills it in."))
                    }
                    note(SL("With it, Fugue also recognizes sessions you start by typing the command in a terminal."))
                }
            }
        }
    }

    private func note(_ text: String, warning: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
    }
}
