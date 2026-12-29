import Foundation
import FugueFoundation

extension CodingAgent {
    /// Codex and TRAE keep their account, settings and conversations in one folder, which a
    /// variable may name.
    public var keepsAccountInFolder: Bool { self == .codex || self == .traex }

    /// What reopens conversation `sessionID`, for a user who starts the agent with a command of
    /// their own.
    public func resumeArguments(sessionID: String) -> String {
        switch self {
        case .codex, .traex: return "resume \(sessionID)"
        case .agy: return "--conversation \(sessionID)"
        default: return "--resume \(sessionID)"
        }
    }
}

/// The folder Codex or TRAE keeps its account and conversations in, told from its processes. A new
/// terminal's agent has the usual one, and with it perhaps another account.
/// fugue-server's `agent_launch/claude_setup` knows more (what the user's shell profile sets) and
/// is asked first.
public enum AgentConfigFolder {
    /// The usual folder.
    public static func usual(of agent: CodingAgent) -> URL {
        agent == .traex ? CodexTitleResolver.defaultTraexDataDirectory() : CodexTitleResolver.defaultDataDirectory()
    }

    /// The folder `agent` has with `environment`, for a user whose home is `home` unless that names one.
    static func folder(of agent: CodingAgent, environment: [String: String], home: URL) -> URL {
        func named(_ name: String) -> URL? {
            guard let value = environment[name], !value.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        let home = named("HOME") ?? home
        if agent == .traex {
            return named("TRAECLI_HOME") ?? named("TRAE_HOME")?.appendingPathComponent("cli") ?? home.appendingPathComponent(".trae/cli")
        }
        return named("CODEX_HOME") ?? home.appendingPathComponent(".codex")
    }

    /// Whether one of the processes `pids` has `agent` use another folder than the usual one; nil
    /// when none can be read.
    public static func isOwn(
        of agent: CodingAgent,
        pids: [Int32],
        usual: URL? = nil,
        environment: (Int32) -> [String: String]? = ProcessEnvironment.read
    ) -> Bool? {
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        let usual = resolved(usual ?? self.usual(of: agent))
        let folders = pids.compactMap(environment).map { resolved(folder(of: agent, environment: $0, home: FuguePaths.effectiveHomeDirectoryURL())) }
        return folders.isEmpty ? nil : folders.contains { $0 != usual }
    }

    /// Whether conversation `sessionID` is in the folder a Claude Code, Codex or TRAE usually has.
    public static func usualHas(_ agent: CodingAgent, _ sessionID: String) -> Bool {
        switch agent {
        case .codex, .traex:
            return CodexAgentAdapter.rollout(threadID: sessionID, dataDirectory: usual(of: agent)) != nil
        case .claude:
            let files = FileManager.default
            let folders = ClaudeAgentAdapter.configDirectories(homeDirectory: FuguePaths.effectiveHomeDirectoryURL(), environment: ProcessInfo.processInfo.environment)
            guard let projects = folders.first?.appendingPathComponent("projects") else { return false }
            return ((try? files.contentsOfDirectory(atPath: projects.path)) ?? []).contains {
                files.fileExists(atPath: projects.appendingPathComponent($0).appendingPathComponent(sessionID + ".jsonl").path)
            }
        default:
            return false
        }
    }
}
