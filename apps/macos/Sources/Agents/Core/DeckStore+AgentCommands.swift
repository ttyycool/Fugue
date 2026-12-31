import Foundation
import FugueServerSettingsKit

extension DeckServerFeatureName {
    /// `agent.commands.*`, `agent.launch {command_id}` and a block's `agent_command`: the commands
    /// the user registered for coding agents.
    public static let agentCommands = "agent_commands.v1"
}

/// The registered command a terminal's agent runs on, or was to run on (`agent_command`).
public struct DeckBlockAgentCommand: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// `starting`, `running` or `failed`.
    public var state: String
    public var code: String?
    public var details: AgentCommandDetails?

    public init(id: String, name: String, state: String, code: String? = nil, details: AgentCommandDetails? = nil) {
        self.id = id
        self.name = name
        self.state = state
        self.code = code
        self.details = details
    }
}

extension DeckBlockSnapshot {
    /// The registered command its agent runs on, by name; nil when that did not start.
    var runningCommandName: String? { agent_command.flatMap { $0.state == "failed" ? nil : $0.name } }
}

/// A registered command that did not start its agent: nothing took the message.
public struct DeckCommandFailure: Error, Equatable, Sendable {
    public var commandID: String
    public var name: String
    public var problem: AgentCommandProblem
    /// The last lines its terminal showed, when it came that far.
    public var output: String?
    /// There was a message for it, which is back in the composer.
    public var heldMessage = false

    public init(commandID: String, name: String, problem: AgentCommandProblem, output: String? = nil) {
        self.commandID = commandID
        self.name = name
        self.problem = problem
        self.output = output
    }
}

/// A registered command to start, and the name to speak of it by.
public struct DeckAgentCommandRef: Equatable, Sendable {
    public var id: String
    public var name: String
}

/// A registered command's models, as the command itself lists them.
enum DeckCommandModels: Equatable {
    case loading
    case listed([DeckAppServerModel])
    /// It listed none; the problem, when that is known.
    case failed(AgentCommandProblem)
}

extension AgentCommandDTO {
    /// The kind of agent it starts; nil for one Fugue Agents does not know.
    public var preset: DeckAgentPreset? { DeckAgentPreset(serverAgentID: agent) }
}

/// The commands registered on a host (Settings › Integrations › Agent Commands): choosing one for a
/// new conversation, its models, and what shows when it did not start. A command never falls back
/// to the agent's usual one.
extension DeckStore {
    // MARK: The list

    func refreshAgentCommands(hostID: String) async {
        guard !isDemoShowcase, directServerFeatures[hostID]?.contains(DeckServerFeatureName.agentCommands) == true,
              let client = connectedClient(hostID: hostID) else { return }
        struct Reply: Decodable { var commands: [AgentCommandDTO] }
        guard let data = try? await client.rpcRaw(method: "agent.commands.list"),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else { return }
        let commands = reply.commands.filter { $0.preset != nil }
        guard agentCommandsByHost[hostID] ?? [] != commands else { return }
        // What an edited command listed, or failed with, says nothing of it as it is now.
        for old in agentCommandsByHost[hostID] ?? [] where commands.first(where: { $0.id == old.id })?.command != old.command {
            agentCommandModels[Self.commandKey(hostID: hostID, id: old.id)] = nil
        }
        for command in commands { agentCommandNames[Self.commandKey(hostID: hostID, id: command.id)] = command.display_name }
        agentCommandsByHost[hostID] = commands
    }

    static func commandKey(hostID: String, id: String) -> String { "\(hostID)::\(id)" }

    // MARK: The composer

    /// The registered command the composer is on: the one picked for a new conversation, or the one
    /// the open conversation's agent runs on.
    public var composerAgentCommand: DeckBlockAgentCommand? {
        guard pendingAgentSwitch == nil else { return nil }
        if hasActiveThread {
            guard let command = selectedBlock?.agent_command, command.state != "failed" else { return nil }
            return command
        }
        guard let command = agentCommandRef(hostID: effectiveComposerHostID, id: activeDraft?.commandID) else { return nil }
        return DeckBlockAgentCommand(id: command.id, name: command.name, state: "starting")
    }

    /// A command picked earlier, by the name it has, or had until it was removed: starting it then
    /// says so, and never starts the usual command in its place.
    func agentCommandRef(hostID: String, id: String?) -> DeckAgentCommandRef? {
        guard let id else { return nil }
        return DeckAgentCommandRef(id: id, name: agentCommandNames[Self.commandKey(hostID: hostID, id: id)] ?? "")
    }

    /// The commands the model picker offers: every one for a new conversation; in an open one, only
    /// its own, to switch its model.
    public var pickerAgentCommands: [AgentCommandDTO] {
        let all = agentCommandsByHost[effectiveComposerHostID] ?? []
        guard hasActiveThread else { return all }
        return all.filter { $0.id == composerAgentCommand?.id }
    }

    /// The quota shown for an agent is the usual account's: not that of a conversation on another.
    public var composerIsOnOwnAccount: Bool {
        guard pendingAgentSwitch == nil else { return false }
        return composerAgentCommand != nil || (hasActiveThread && selectedBlock?.own_account == true)
    }

    // MARK: Its models

    func models(ofCommand id: String) -> DeckCommandModels? {
        guard agentCommandsByHost[effectiveComposerHostID]?.contains(where: { $0.id == id }) == true else {
            return .failed(AgentCommandProblem(kind: .notRegistered))
        }
        return agentCommandModels[Self.commandKey(hostID: effectiveComposerHostID, id: id)]
    }

    /// The models of the command the composer is on; nil without one.
    var composerCommandModels: [DeckAppServerModel]? {
        guard let command = composerAgentCommand else { return nil }
        if case .listed(let models) = models(ofCommand: command.id) { return models }
        return []
    }

    /// Asks a command for its models, once; again with `refresh`.
    public func loadCommandModels(id: String, refresh: Bool = false) {
        let hostID = effectiveComposerHostID
        let key = Self.commandKey(hostID: hostID, id: id)
        switch agentCommandModels[key] {
        case .loading: return
        case .listed where !refresh: return
        default: break
        }
        guard let client = connectedClient(hostID: hostID),
              let agent = agentCommandsByHost[hostID]?.first(where: { $0.id == id })?.preset else { return }
        agentCommandModels[key] = .loading
        Task { [weak self] in
            let models = await Self.commandModels(client: client, id: id, agent: agent, refresh: refresh)
            // Edited or removed while it was asked.
            guard let self, self.agentCommandModels[key] == .loading else { return }
            self.agentCommandModels[key] = models
        }
    }

    private static func commandModels(client: DeckServerClient, id: String, agent: DeckAgentPreset, refresh: Bool) async -> DeckCommandModels {
        struct Reply: Decodable {
            var models_state: String?
            var models: [DeckServerAgentCatalog.Model]?
            var models_error: String?
            var details: AgentCommandDetails?
        }
        guard let data = try? await client.rpcRaw(method: "agent.commands.models", params: ["id": id, "refresh": refresh], timeout: commandTimeout),
              let reply = try? JSONDecoder().decode(Reply.self, from: data) else {
            return .failed(AgentCommandProblem(kind: .noModels))
        }
        let models = DeckModelCatalog.models(fromServer: reply.models ?? [], agent: agent)
        if reply.models_state == "ok", !models.isEmpty { return .listed(models) }
        return .failed(AgentCommandProblem(code: reply.models_error, details: reply.details) ?? AgentCommandProblem(kind: .noModels))
    }

    /// The command is run once before it is started, or asked: its shell's startup is in that.
    static let commandTimeout: TimeInterval = 90

    /// A model of a registered command picked for the new conversation, which is on that command
    /// from now. "" is the command's own default; a name it does not list goes to it as it is.
    public func pickCommandModel(commandID: String, modelID: String) {
        guard let agent = agentCommandsByHost[effectiveComposerHostID]?.first(where: { $0.id == commandID })?.preset else { return }
        let name = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hasActiveThread else {
            if composerAgentCommand?.id == commandID { selectComposerModel(name) }
            return
        }
        ensureActiveDraftExists()
        var model: DeckAppServerModel?
        if case .listed(let models) = models(ofCommand: commandID) { model = models.first { $0.model == name } }
        // The level picked before belongs to another agent or command.
        let carried = activeDraft?.commandID == commandID ? activeDraft?.effort : nil
        activeDraft?.agent = agent
        activeDraft?.commandID = commandID
        activeDraft?.modelID = name
        let effort = Self.reconciledEffort(current: carried ?? model?.defaultEffort, for: model)
        activeDraft?.effort = effort
        activeDraft?.serviceTier = nil
        commandFailures[activeComposerKey] = nil
        syncActiveDraftToPendingTab()
    }

    // MARK: Starting

    /// What the composer shows over the message a command did not take.
    public var activeCommandFailure: DeckCommandFailure? { commandFailures[activeComposerKey] }

    /// The command being started in the new tab shown: it is looked at first, which takes a moment.
    public var startingCommandName: String? {
        guard let tab = activePendingTab, launchingPendingTabID == tab.id else { return nil }
        return composerAgentCommand?.name
    }

    /// 重试: the message in the composer again, or the command alone when there is none.
    public func retryCommandLaunch() {
        guard let failure = activeCommandFailure else { return }
        if !draftText(for: activeComposerKey).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(contextChipsByThread[activeComposerKey] ?? []).isEmpty {
            sendComposerMessage()
        } else if let tab = activePendingTab {
            commandFailures["pending-tab::\(tab.id)"] = nil
            Task { await launchAgentInPendingTab(tabID: tab.id, agent: tab.selectedAgent) }
        } else {
            showToast("先写一条消息，再重试 \(failure.name)")
        }
    }

    /// A new conversation's command did not start: the conversation stays, its message back in the
    /// composer, and why above it.
    func heldBackByCommandFailure(_ failure: DeckCommandFailure, composerKey key: String, prompt: String?) {
        var failure = failure
        failure.heldMessage = prompt != nil
        commandFailures[key] = failure
        guard let prompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        keepUnsentImages(takePromptImages(for: prompt), threadKey: key)
        restoreUnsentPrompt(prompt, composerKey: key)
    }

    /// The same for a conversation begun with no tab of its own: it gets one in the list, where it
    /// waits for another try.
    func heldBackByCommandFailure(_ failure: DeckCommandFailure, draft: DeckDraftThread, prompt: String) {
        let tab = draft.existingSessionID.map { createNewTab(hostID: draft.hostID, sessionID: $0, cwd: draft.cwd, agent: draft.agent) }
            ?? createNewSession(hostID: draft.hostID, cwd: draft.cwd, agent: draft.agent).tab
        var kept = draft
        kept.existingSessionID = tab.sessionID
        activeDraft = kept
        syncActiveDraftToPendingTab()
        if let index = pendingTabs.firstIndex(where: { $0.id == tab.id }) { pendingTabs[index].firstPrompt = prompt }
        heldBackByCommandFailure(failure, composerKey: "pending-tab::\(tab.id)", prompt: prompt)
    }

    /// A new tab's name in the list and over the conversation: once its command did not take the
    /// message, the message's first line.
    func shownTitle(of tab: DeckPendingTab) -> String {
        guard commandFailures["pending-tab::\(tab.id)"] != nil, tab.title == "新建 Agent",
              let line = tab.firstPrompt?.split(whereSeparator: \.isNewline).first else { return tab.title }
        return String(line.prefix(48))
    }

    /// Whether the agent of the command just started in `created` came up. Throws when it did not,
    /// its terminal closed again: another try starts in a new one. A command that takes longer than
    /// this is left to its terminal.
    func confirmCommandStarted(_ launch: DeckAgentLaunch, client: DeckServerClient, created: DeckCreatedTab) async throws {
        guard let registered = launch.registered, !created.blockID.isEmpty else { return }
        // Listed once it runs: a tab that shows for a moment and goes again says nothing.
        windowsClosingForLaunch[created.windowID] = Date()
        var failed = false
        defer {
            if !failed {
                windowsClosingForLaunch.removeValue(forKey: created.windowID)
                hosts.map(\.id).forEach(reapplyVisibleSessions(hostID:))
            }
        }
        struct Session: Decodable { var windows: [DeckWindowSnapshot] }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            guard let data = try? await client.rpcRaw(method: "session.view", params: ["session_id": created.sessionID]),
                  let session = try? JSONDecoder().decode(Session.self, from: data),
                  let block = session.windows.flatMap(\.blocks).first(where: { $0.block_id == created.blockID }) else { return }
            guard let command = block.agent_command, command.state != "running" else { return }
            if command.state == "failed" {
                failed = true
                let output = await lastOutput(client: client, blockID: created.blockID)
                _ = try? await client.rpcRaw(method: "window.close", params: ["window_id": created.windowID])
                throw DeckCommandFailure(
                    commandID: registered.id, name: command.name,
                    problem: AgentCommandProblem(code: command.code, details: command.details) ?? AgentCommandProblem(kind: .didNotStart),
                    output: output)
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// The last lines a terminal shows below the command that was typed into it, without the prompt
    /// that came back.
    private func lastOutput(client: DeckServerClient, blockID: String) async -> String? {
        guard let data = try? await client.rpcRaw(method: "block.capture", params: ["block_id": blockID]),
              let output = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["output"] as? String else { return nil }
        return Self.commandOutput(onScreen: output)
    }

    /// The message was in the typed line, so the lines up to it are left out: what is shown is what
    /// the command said.
    nonisolated static func commandOutput(onScreen screen: String) -> String? {
        var lines = screen.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        // The shell's prompt, drawn again.
        if lines.count > 1 { lines.removeLast() }
        if let typed = lines.lastIndex(where: { $0.contains("launch-prompts/") || $0.hasSuffix(".txt')\"") }) {
            lines.removeFirst(typed + 1)
        } else if !lines.isEmpty {
            lines.removeFirst()
        }
        let said = lines.filter { !$0.isEmpty }.suffix(4).joined(separator: "\n")
        return said.isEmpty ? nil : said
    }
}
