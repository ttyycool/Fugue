import Foundation

/// A command the user registered for a coding agent (`agent.commands.*`, `agent_commands.v1`).
public struct AgentCommandDTO: Decodable, Equatable, Identifiable, Sendable {
    public var id: String
    public var command: String
    /// The name the user gave it; nil: shown as the command.
    public var name: String?
    public var display_name: String
    /// `claude`, `codex`, …
    public var agent: String
    public var config_dir: String?
    /// A check filled the folder in, not the user.
    public var config_dir_read: Bool?
}

struct AgentCommandListDTO: Decodable {
    var commands: [AgentCommandDTO]
    var config_dir_checked: [String]?
}

/// What `agent.commands.check` found.
public struct AgentCommandCheckDTO: Decodable, Equatable, Sendable {
    /// Why the command cannot be used as it is registered; nil: it can.
    public var code: String?
    /// The parts of the reason (`AgentCommandProblem`).
    public var details: AgentCommandDetails?
    /// The agent it starts; nil when it runs but does not say which one it is.
    public var agent: String?
    public var version: String?
    public var config_dir: String?
    /// How many models it lists; nil: none.
    public var models: Int?

    public init(code: String? = nil, details: AgentCommandDetails? = nil, agent: String? = nil, version: String? = nil,
                config_dir: String? = nil, models: Int? = nil) {
        self.code = code
        self.details = details
        self.agent = agent
        self.version = version
        self.config_dir = config_dir
        self.models = models
    }

    /// What the check says of a command registered, or filled in, as this agent and folder. The
    /// facts are compared here, so that a form changed after its check says so at once.
    public func finding(agent wanted: String?, configDir: String?) -> AgentCommandFinding {
        switch code.flatMap(AgentCommandProblem.Kind.init(rawValue:)) {
        case .missing: return .missing
        case .didNotStart: return .didNotStart
        default: break
        }
        if let agent, let wanted, agent != wanted { return .otherAgent }
        let filled = configDir?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !filled.isEmpty {
            if let config_dir {
                if !Self.sameFolder(config_dir, filled) { return .otherFolder }
            } else if code == AgentCommandProblem.Kind.configDirUnreadable.rawValue {
                return .folderUnreadable
            }
        }
        return agent == nil ? .unknownAgent : .usable
    }

    public static func sameFolder(_ a: String, _ b: String) -> Bool {
        func path(_ raw: String) -> String {
            let expanded = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
            return (expanded as NSString).standardizingPath
        }
        return path(a) == path(b)
    }
}

public enum AgentCommandFinding: Equatable, Sendable {
    case usable, unknownAgent, missing, didNotStart, otherAgent, otherFolder, folderUnreadable
}

/// The parts of a reason a registered command was not started for.
public struct AgentCommandDetails: Codable, Equatable, Sendable {
    /// The command's name, when the shell does not know it.
    public var word: String?
    /// The folder or the agent that is registered, and the one the command uses.
    public var registered: String?
    public var found: String?

    public init(word: String? = nil, registered: String? = nil, found: String? = nil) {
        self.word = word
        self.registered = registered
        self.found = found
    }
}

/// Why a registered command was refused or not started, worded for the user in the settings
/// language. The Terminal and Fugue Agents say it with the same words; the server's code is never
/// shown.
public struct AgentCommandProblem: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case invalid = "agent_command_invalid"
        case secret = "agent_command_secret"
        case duplicate = "agent_command_duplicate"
        case configDirPath = "agent_command_config_dir_path"
        case notRegistered = "agent_command_not_registered"
        case missing = "agent_command_missing"
        case didNotStart = "agent_command_did_not_start"
        case otherAgent = "agent_command_other_agent"
        case configDir = "agent_command_config_dir"
        case configDirUnreadable = "agent_command_config_dir_unreadable"
        case noModels = "agent_command_no_models"
    }

    public var kind: Kind
    public var details: AgentCommandDetails

    public init(kind: Kind, details: AgentCommandDetails = AgentCommandDetails()) {
        self.kind = kind
        self.details = details
    }

    public init?(code: String?, details: AgentCommandDetails? = nil) {
        guard let kind = code.flatMap(Kind.init(rawValue:)) else { return nil }
        self.init(kind: kind, details: details ?? AgentCommandDetails())
    }

    /// A request's error, `<code>: <text>`; nil for any other error.
    public init?(errorMessage: String, details: AgentCommandDetails? = nil) {
        self.init(code: errorMessage.split(separator: ":", maxSplits: 1).first.map(String.init), details: details)
    }

    /// What is wrong, in a sentence.
    public var reason: String {
        switch kind {
        case .invalid: return SL("Enter one command with its own arguments. Put anything longer in an alias or a script.")
        case .secret: return SL("The command contains a key or password. Put it in a script and register that.")
        case .duplicate: return SL("This command is already registered.")
        case .configDirPath: return SL("Enter the config folder's full path, such as ~/.claude-work.")
        case .notRegistered: return SL("The command is no longer registered.")
        case .missing: return SL(format: "Command not found: %@.", details.word ?? "")
        case .didNotStart: return SL("The command ended before its agent had started.")
        case .otherAgent:
            return SL(format: "It is registered for %@, but starts %@.", details.registered ?? "", details.found ?? "")
        case .configDir:
            return SL(format: "The config folder is not the registered one: %@ is registered, this launch would use %@.",
                      details.registered ?? "", details.found ?? "")
        case .configDirUnreadable: return SL("Its config folder could not be read, so it was not started.")
        case .noModels: return SL("The command returned no list of models.")
        }
    }

    /// What to do about it before trying again; empty when there is nothing more to say.
    public var advice: String {
        switch kind {
        case .missing: return SL("It may have been renamed or deleted. Enter its present name in Settings, then try again.")
        case .didNotStart: return SL("Run the command in a terminal to see why, then try again.")
        case .otherAgent: return SL("Check the command in Settings, then try again.")
        case .configDir: return SL("Check whether the command was changed, or update the config folder in Settings, then try again.")
        case .configDirUnreadable: return SL("Check the command in Settings. Without a config folder there, it starts unchecked.")
        case .notRegistered: return SL("Register it again in Settings.")
        case .invalid, .secret, .duplicate, .configDirPath, .noModels: return ""
        }
    }
}

extension ServerSettingsStore {
    /// How long a check may take: the login shell is started a few times, and the command asked for
    /// its models.
    static let agentCommandCheckTimeout: TimeInterval = 120

    /// Saves a command (a new one without `id`) as it is filled in; the problem when it was refused.
    public func saveAgentCommand(id: String?, command: String, name: String, agent: String, configDir: String, configDirRead: Bool) async -> String? {
        var params: [String: Any] = [
            "command": command, "name": name, "agent": agent, "config_dir": configDir, "config_dir_read": configDirRead,
        ]
        if let id { params["id"] = id }
        let saved = await change(.agentCommands) {
            _ = try await self.call(id == nil ? "agent.commands.add" : "agent.commands.update", params)
        }
        guard !saved else { return nil }
        // Said in the form, not under the list.
        let error = errors.removeValue(forKey: .agentCommands) ?? ""
        return AgentCommandProblem(errorMessage: error)?.reason ?? error
    }

    @discardableResult
    public func removeAgentCommand(id: String) async -> Bool {
        let removed = await change(.agentCommands) { _ = try await self.call("agent.commands.remove", ["id": id]) }
        if removed { agentCommandChecks[id] = nil }
        return removed
    }

    /// Runs a command as it is filled in, saving nothing.
    public func checkAgentCommand(command: String, agent: String?, configDir: String) async throws -> AgentCommandCheckDTO {
        try await decode(AgentCommandCheckDTO.self, "agent.commands.check",
                         ["command": command, "agent": agent ?? "", "config_dir": configDir], timeout: Self.agentCommandCheckTimeout)
    }

    /// Checks a registered command. Its empty folder is filled in with the one that was read.
    public func checkAgentCommand(_ item: AgentCommandDTO) async {
        guard checkingAgentCommands.insert(item.id).inserted else { return }
        defer { checkingAgentCommands.remove(item.id) }
        do {
            let found = try await decode(AgentCommandCheckDTO.self, "agent.commands.check", ["id": item.id], timeout: Self.agentCommandCheckTimeout)
            // Edited or removed meanwhile: it says nothing of the command as it is now.
            guard agentCommands.first(where: { $0.id == item.id }) == item else { return }
            agentCommandChecks[item.id] = found
            if item.config_dir == nil, let folder = found.config_dir, found.agent == nil || found.agent == item.agent {
                await change(.agentCommands) {
                    _ = try await self.call("agent.commands.update", ["id": item.id, "config_dir": folder, "config_dir_read": true])
                }
            }
        } catch {
            errors[.agentCommands] = AgentCommandProblem(errorMessage: error.localizedDescription)?.reason ?? error.localizedDescription
        }
    }
}
