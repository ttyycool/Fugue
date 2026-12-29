import Foundation
import FugueServerSettingsKit

extension DeckServerFeatureName {
    /// Contract C3: `agent.catalog`, `agent.launch`.
    public static let agentLaunch = "agent_launch.v1"
    /// `agent.launch {agent: "cursor", prompt}` puts the prompt on Cursor's command line after
    /// `--`, a one-word prompt with a trailing space (none of its commands is run).
    public static let agentLaunchCursorPrompt = "agent_launch.cursor_prompt.v1"
    /// The same for `agent.launch {agent: "claude", prompt}` (Claude Code's own commands:
    /// `update`, `doctor`, ...).
    public static let agentLaunchClaudePrompt = "agent_launch.claude_prompt.v1"
    /// The same for Codex and TRAE (after `--`) and Antigravity (`-i`), each in a form that is
    /// only ever the agent's prompt.
    public static let agentLaunchCodexPrompt = "agent_launch.codex_prompt.v1"
    public static let agentLaunchTraexPrompt = "agent_launch.traex_prompt.v1"
    public static let agentLaunchAgyPrompt = "agent_launch.agy_prompt.v1"
    /// `agent.launch {trust_folder: true}`: an agent that asks whether its folder is trusted is
    /// told so by the server.
    public static let agentLaunchTrustFolder = "agent_launch.trust_folder.v1"
}

extension DeckAgentPreset {
    /// The agent's id in fugue-server's `agent.catalog` / `agent.launch`.
    public var serverAgentID: String {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .trae: return "traex"
        case .agy: return "agy"
        case .cursor: return "cursor"
        }
    }

    public init?(serverAgentID: String) {
        guard let preset = DeckAgentPreset.allCases.first(where: { $0.serverAgentID == serverAgentID }) else { return nil }
        self = preset
    }
}

/// Where `agent.launch` opens the agent's terminal.
public enum DeckAgentLaunchTarget: Equatable, Sendable {
    case newSession
    case newWindow(sessionID: String)
    case split(blockID: String, direction: String)

    var params: [String: Any] {
        switch self {
        case .newSession: return ["target": "new_session"]
        case .newWindow(let sessionID): return ["target": ["kind": "new_window", "session_id": sessionID]]
        case .split(let blockID, let direction):
            return ["target": ["kind": "split", "block_id": blockID, "direction": direction]]
        }
    }
}

/// An agent Deck starts in a new terminal tab or pane: what it asks the server for (`agent.launch`,
/// contract C3), and the command line Deck builds itself for a server without `agent_launch.v1`.
/// Both say the same: Deck's model, effort and Antigravity orchestrator rules decide the options
/// (`DeckModelCatalog.launchSettings`), Codex and TRAE skip their update screen, Claude Code
/// starts in the mode its picker shows and every other agent in its bypass mode. A new
/// conversation's first prompt goes on the agent's command line (`withFirstPrompt`); Deck types it
/// itself, once the agent takes input, only when it carries pasted images or is a lone `/command`,
/// or when the host's server cannot pass it.
public struct DeckAgentLaunch: Equatable, Sendable {
    public var agent: DeckAgentPreset
    public var model: String?
    public var effort: String?
    /// Antigravity's `--settings` (its orchestrator's planner and executor).
    public var agySettings: String?
    /// `agent.launch`'s `permission_mode`: the Claude picker's raw value, `bypass` for the others.
    public var permissionMode: String
    /// Deck's own command line, for a server without `agent_launch.v1`.
    public var command: [String]
    /// The first prompt, on the agent's command line (`agent.launch`'s `prompt`, and after `--`
    /// in `command`); nil when Deck types it once the agent takes input.
    public var prompt: String? = nil
    /// Codex's speed other than the standard one (a service tier id such as "priority"):
    /// `agent.launch`'s `speed` (and `fast_mode` for "priority", for a server without `speed`),
    /// and `-c service_tier="…"` on Deck's own command line.
    public var serviceTier: String? = nil
    /// The registered command that starts the agent; nil: the agent's usual one. Only a server
    /// that keeps such commands starts one.
    public var registered: DeckAgentCommandRef? = nil

    public var skipUpdateCheck: Bool { agent == .codex || agent == .trae }

    public static func make(
        agent: DeckAgentPreset,
        modelID: String?,
        effort: String?,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        antigravityCatalog: [DeckAppServerModel] = [],
        claudeMode: DeckClaudePermissionMode,
        serviceTier: String? = nil
    ) -> DeckAgentLaunch {
        // Only a speed other than the standard one goes on a launch: without one Codex starts
        // with its own.
        let tier = agent == .codex ? serviceTier.flatMap { $0.isEmpty || $0 == DeckServiceTier.standardID ? nil : $0 } : nil
        let settings = DeckModelCatalog.launchSettings(
            agent: agent, modelID: modelID, effort: effort,
            antigravityOrchestrator: antigravityOrchestrator, antigravityCatalog: antigravityCatalog
        )
        let command = DeckModelCatalog.cliLaunchArguments(
            agent: agent, modelID: modelID, effort: effort,
            antigravityOrchestrator: antigravityOrchestrator, antigravityCatalog: antigravityCatalog,
            serviceTier: tier
        ) + DeckLaunchPermissions.arguments(for: agent, claudeMode: claudeMode)
        return DeckAgentLaunch(
            agent: agent,
            model: settings.model,
            effort: settings.effort,
            agySettings: settings.agySettings,
            // An agent without a bypass mode starts as it is: the server refuses "bypass" for it.
            permissionMode: agent == .claude ? claudeMode.rawValue
                : (DeckLaunchPermissions.bypassArguments(for: agent) == nil ? "default" : "bypass"),
            command: command,
            serviceTier: tier
        )
    }

    /// The agents whose new conversation starts with its first prompt on their command line: every
    /// agent Deck starts takes an initial prompt as an argument and stays interactive. Typed, the
    /// text and its Enter could reach the agent in one read (before its input is up, or while it
    /// is busy starting), which Ink (Claude Code, Cursor's CLI) and Codex's paste-burst rule take
    /// as a new line in the box, so the prompt stayed in the input box unsent: Cursor's CLI
    /// (build 666), Claude Code starting slowly with SessionStart hooks and plugins (2.1.348), and
    /// Codex/TRAE attached to the server's app-server, where Deck took the still screen of a slow
    /// start for its input (the second prompt went through the app-server and worked).
    public static let commandLinePromptAgents: Set<DeckAgentPreset> = Set(DeckAgentPreset.allCases)

    /// The server feature that says `agent.launch` passes `agent`'s first prompt safely
    /// (`agent_launch.<agent>_prompt.v1`); nil for an agent whose prompt Deck types.
    public static func commandLinePromptFeature(for agent: DeckAgentPreset) -> String? {
        switch agent {
        case .cursor: return DeckServerFeatureName.agentLaunchCursorPrompt
        case .claude: return DeckServerFeatureName.agentLaunchClaudePrompt
        case .codex: return DeckServerFeatureName.agentLaunchCodexPrompt
        case .trae: return DeckServerFeatureName.agentLaunchTraexPrompt
        case .agy: return DeckServerFeatureName.agentLaunchAgyPrompt
        }
    }

    /// The first prompt Deck puts on the command line of a new conversation, nil when it types it
    /// once the agent takes input (`commandLinePromptAgents`). A prompt with pasted images is
    /// typed (the images go through the clipboard or as files the text names), and so is a lone
    /// `/command`, which the agents run only as typed input.
    public static func commandLinePrompt(agent: DeckAgentPreset, prompt: String?, hasImages: Bool) -> String? {
        guard commandLinePromptAgents.contains(agent), !hasImages else { return nil }
        let text = (prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("/") else { return nil }
        return text
    }

    /// The first prompt as `agent`'s command line carries it, so that it is only ever the prompt.
    /// The same rule as the server's (`agent_launch::command::prompt_argument`):
    /// - Cursor's CLI and Claude Code run one of their commands for a lone word that names one,
    ///   also after `--` (`cursor-agent -- status`, `claude -- update`); Codex and TRAE get the
    ///   same: a one-word prompt goes with a trailing space, which names none.
    public static func promptArgument(_ trimmed: String, agent: DeckAgentPreset = .cursor) -> String {
        let bareWord = !trimmed.isEmpty && trimmed.unicodeScalars.allSatisfy {
            ($0.isASCII && (CharacterSet.alphanumerics.contains($0))) || $0 == "-" || $0 == "_" || $0 == "."
        }
        switch agent {
        case .claude, .cursor, .codex, .trae: return bareWord ? trimmed + " " : trimmed
        case .agy: return trimmed
        }
    }

    /// The words that carry `prompt` at the end of `agent`'s command line: after `--` (a prompt
    /// starting with `-` is no option, nor the value of a variadic option before it, and a lone
    /// word no subcommand), Antigravity's `-i`.
    public static func promptWords(_ prompt: String, agent: DeckAgentPreset) -> [String] {
        let argument = promptArgument(prompt, agent: agent)
        switch agent {
        case .agy: return ["-i", argument]
        case .claude, .cursor, .codex, .trae: return ["--", argument]
        }
    }

    /// This launch with `prompt` as its first prompt on the command line: `agent.launch`'s `prompt`,
    /// and `promptWords` at the end of Deck's own command line.
    public func withFirstPrompt(_ prompt: String) -> DeckAgentLaunch {
        var copy = self
        copy.prompt = prompt
        copy.command += Self.promptWords(prompt, agent: agent)
        return copy
    }

    /// `agent.launch`'s parameters.
    public func launchParams(target: DeckAgentLaunchTarget, cwd: String?, label: String?, sessionLabel: String?,
                             focus: Bool) -> [String: Any] {
        var params = target.params
        if let registered { params["command_id"] = registered.id } else { params["agent"] = agent.serverAgentID }
        params["permission_mode"] = permissionMode
        params["focus"] = focus
        // The folder was picked in Fugue Agents: the agent does not ask about it again.
        params["trust_folder"] = true
        if skipUpdateCheck { params["skip_update_check"] = true }
        if let model, !model.isEmpty { params["model"] = model }
        if let effort, !effort.isEmpty { params["effort"] = effort }
        if let agySettings, !agySettings.isEmpty { params["agy_settings"] = agySettings }
        // `speed` (a tier id) wins over `fast_mode` on a server that knows it; an older server
        // still gets Fast from `fast_mode`.
        if let serviceTier, !serviceTier.isEmpty, serviceTier != DeckServiceTier.standardID {
            params["speed"] = serviceTier
            if serviceTier == "priority" { params["fast_mode"] = true }
        }
        if let prompt, !prompt.isEmpty { params["prompt"] = prompt }
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let label = DeckServerClient.cleanLabel(label) { params["label"] = label }
        if let sessionLabel = DeckServerClient.cleanLabel(sessionLabel) { params["session_label"] = sessionLabel }
        return params
    }
}

extension DeckServerClient {
    /// Starts an agent in a new session, tab or split (`agent.launch`): the server builds its
    /// command line for its own shell and types it at the shell's first prompt.
    /// `requireCwd`: the server refuses a `cwd` that is not there (`fs.dirs`) instead of starting
    /// in its home.
    public func launchAgent(_ launch: DeckAgentLaunch, target: DeckAgentLaunchTarget, cwd: String?, label: String?,
                            sessionLabel: String? = nil, focus: Bool = false, requireCwd: Bool = false) async throws -> DeckCreatedTab {
        var params = launch.launchParams(target: target, cwd: cwd, label: label, sessionLabel: sessionLabel, focus: focus)
        if requireCwd, params["cwd"] != nil { params["require_cwd"] = true }
        let data: Data
        do {
            data = try await rpcRaw(method: "agent.launch", params: params, timeout: launch.registered == nil ? nil : DeckStore.commandTimeout)
        } catch {
            guard let registered = launch.registered else { throw error }
            let parts = ((error as NSError).userInfo[Self.errorDataKey] as? [String: Any])
                .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { try? JSONDecoder().decode(AgentCommandDetails.self, from: $0) }
            guard let problem = AgentCommandProblem(errorMessage: error.localizedDescription, details: parts) else { throw error }
            throw DeckCommandFailure(commandID: registered.id, name: registered.name, problem: problem)
        }
        let result = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        guard let windowID = result["window_id"] as? String, !windowID.isEmpty,
              let sessionID = result["session_id"] as? String, !sessionID.isEmpty else {
            throw DeckTerminalError.invalidResponse("agent.launch 未返回新标签页")
        }
        return DeckCreatedTab(blockID: (result["block_id"] as? String) ?? "", windowID: windowID, sessionID: sessionID,
                              replacedModel: (result["model_replaced"] as? [String: Any])?["used"] as? String)
    }

    /// The agents installed on the server's machine, with their models, efforts and permission
    /// modes (`agent.catalog`).
    /// With `codexBlockID`, Codex's entry only: the models of the provider the Codex conversation
    /// in that tab runs on (an older server gives the usual entry).
    public func agentCatalog(refresh: Bool = false, codexBlockID: String? = nil) async throws -> DeckServerAgentCatalog {
        var params: [String: Any] = ["models": true, "refresh": refresh]
        if let codexBlockID {
            params["agents"] = ["codex"]
            params["block_id"] = codexBlockID
        }
        let data = try await rpcRaw(method: "agent.catalog", params: params)
        return try JSONDecoder().decode(DeckServerAgentCatalog.self, from: data)
    }
}

/// `agent.catalog`: what a server's machine has installed.
public struct DeckServerAgentCatalog: Decodable, Equatable, Sendable {
    public struct Model: Decodable, Equatable, Sendable {
        public var id: String
        public var label: String
        public var description: String?
        public var efforts: [String]
        public var default_effort: String?
        public var is_default: Bool?
        public var context_window: Int?
        /// The speeds besides the standard one (Codex's service tiers); absent or empty when none.
        public var speeds: [Speed]?
        /// The speed the model runs with when none is asked for.
        public var default_speed: String?
        public var hidden: Bool?
    }

    public struct Speed: Decodable, Equatable, Sendable {
        public var id: String
        public var name: String?
        public var description: String?
    }

    public struct PermissionMode: Decodable, Equatable, Sendable {
        public var id: String
        public var label: String
        public var description: String?
    }

    public struct Agent: Decodable, Equatable, Sendable {
        public var id: String
        public var installed: Bool
        public var permission_modes: [PermissionMode]?
        public var models: [Model]?
        public var models_live: Bool?
        /// Codex: the provider `models` belongs to (`model_provider` in its config, or the
        /// conversation's own); absent from an older server.
        public var model_provider: String?
    }

    public var platform: String?
    public var agents: [Agent]

    /// The Deck agents installed there.
    public var installedAgents: Set<DeckAgentPreset> {
        Set(listedAgents)
    }

    /// The installed agents in the order Deck lists agents; an agent of the catalog Deck has no
    /// preset for is left out.
    public var listedAgents: [DeckAgentPreset] {
        let installed = Set(agents.filter(\.installed).map(\.id))
        return DeckAgentPreset.allCases.filter { installed.contains($0.serverAgentID) }
    }

    /// An agent's models as Deck's pickers list them (`DeckModelCatalog.models(fromServer:)`);
    /// nil when the server lists none for it.
    public func models(for agent: DeckAgentPreset) -> [DeckAppServerModel]? {
        guard let entry = agents.first(where: { $0.id == agent.serverAgentID }), let models = entry.models, !models.isEmpty else {
            return nil
        }
        return DeckModelCatalog.models(fromServer: models, agent: agent)
    }

    /// Codex's entry is of a provider other than OpenAI: its models, even when it lists none, are
    /// all there is to offer.
    public var codexHasOwnProvider: Bool {
        guard let provider = agents.first(where: { $0.id == "codex" })?.model_provider else { return false }
        return !provider.isEmpty && provider != "openai"
    }

    /// The Claude Code modes the server starts it in, as Deck's picker names them.
    public var claudePermissionModes: [DeckClaudePermissionMode]? {
        guard let modes = agents.first(where: { $0.id == "claude" })?.permission_modes else { return nil }
        let ids = Set(modes.map(\.id))
        let offered = DeckClaudePermissionMode.allCases.filter {
            ids.contains($0 == .bypassPermissions ? "bypass" : $0.rawValue)
        }
        return offered.isEmpty ? nil : offered
    }
}

extension DeckModelCatalog {
    /// The model, effort and Antigravity settings a Deck launch passes, by Deck's rules: the same
    /// options `cliLaunchArguments` puts on the command line.
    public static func launchSettings(
        agent: DeckAgentPreset,
        modelID: String?,
        effort: String?,
        antigravityOrchestrator: DeckAntigravityOrchestratorConfig? = nil,
        antigravityCatalog: [DeckAppServerModel] = []
    ) -> (model: String?, effort: String?, agySettings: String?) {
        let model = modelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let level = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        func some(_ text: String) -> String? { text.isEmpty ? nil : text }
        switch agent {
        case .claude:
            return (model.lowercased() == "default" ? nil : some(model), some(level), nil)
        case .codex:
            // The effort picked in Deck is the one the tab runs (only an effort Codex knows).
            let known = DeckRunningModel.effortWords.contains(level.lowercased())
            return (some(model), known ? level.lowercased() : nil, nil)
        case .trae:
            return (some(model), nil, nil)
        case .agy:
            if isAntigravityOrchestratorModel(model), let orch = antigravityOrchestrator {
                let settings = antigravityOrchestratorSettingsJSON(config: orch, catalog: antigravityCatalog)
                if orch.isSingleAgentEquivalent {
                    // Mirrors `agy v1.5.17`: identical Planner & Executor run single-agent directly.
                    let plannerEffort = orch.plannerEffort.trimmingCharacters(in: .whitespacesAndNewlines)
                    let usesEffort = !plannerEffort.isEmpty && antigravityAcceptsEffortFlag(forModel: orch.plannerModelID)
                    return (orch.plannerModelID, usesEffort ? plannerEffort : nil, settings.flatMap(some))
                }
                let backing = antigravityOrchestratorBackingModelID(
                    plannerModelID: orch.plannerModelID, requestedModelID: model, catalog: antigravityCatalog
                )
                return (backing, nil, settings.flatMap(some))
            }
            let usesEffort = !level.isEmpty && antigravityAcceptsEffortFlag(forModel: model)
            return (some(model), usesEffort ? level : nil, nil)
        case .cursor:
            // Cursor names effort and speed in the model id (`gpt-5.3-codex-high`).
            return (some(model), nil, nil)
        }
    }

    /// A server's `agent.catalog` models in the form Deck's pickers list: Claude Code's default
    /// model first as "Default (…)" (no `--model`, as Deck's own discovery lists it), then each
    /// model with its efforts.
    public static func models(fromServer models: [DeckServerAgentCatalog.Model], agent: DeckAgentPreset) -> [DeckAppServerModel] {
        func efforts(_ model: DeckServerAgentCatalog.Model) -> [DeckReasoningEffortOption] {
            model.efforts.map { DeckReasoningEffortOption(effort: $0, description: "") }
        }
        func tiers(_ model: DeckServerAgentCatalog.Model) -> [DeckServiceTier] {
            var seen = Set<String>()
            return (model.speeds ?? []).compactMap { speed in
                let id = speed.id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, id != DeckServiceTier.standardID, seen.insert(id).inserted else { return nil }
                return DeckServiceTier(id: id, name: speed.name ?? "", description: speed.description ?? "")
            }
        }
        func defaultSpeed(_ model: DeckServerAgentCatalog.Model) -> String? {
            model.default_speed.flatMap { $0.isEmpty ? nil : $0 }
        }
        var result: [DeckAppServerModel] = []
        if agent == .claude, let def = models.first(where: { $0.is_default == true }) {
            result.append(DeckAppServerModel(
                id: "default", model: "", displayName: "Default (\(def.label))", description: def.description ?? "",
                supportedEfforts: efforts(def), defaultEffort: def.default_effort, contextWindow: def.context_window,
                isDefault: true, serviceTiers: tiers(def), defaultServiceTier: defaultSpeed(def)
            ))
        }
        for model in models {
            result.append(DeckAppServerModel(
                id: model.id, model: model.id, displayName: model.label, description: model.description ?? "",
                supportedEfforts: efforts(model), defaultEffort: model.default_effort, contextWindow: model.context_window,
                hidden: model.hidden == true,
                isDefault: agent != .claude && model.is_default == true,
                serviceTiers: tiers(model), defaultServiceTier: defaultSpeed(model)
            ))
        }
        return result
    }
}
