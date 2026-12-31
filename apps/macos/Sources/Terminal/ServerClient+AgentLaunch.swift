import Foundation
import FugueCodingAgents

/// The server's agent catalog, launch and integrations (contract C3, feature `agent_launch.v1`).
/// The server holds the rules (`server/crates/fugue-server/src/agent_launch/`): the command line
/// that starts or reopens each agent, and installing the Fugue skill and hooks on its machine.
/// Callers fall back to the Swift rules when the server is older or unreachable.
let serverAgentLaunchFeature = "agent_launch.v1"
/// `agent.commands.*` and `agent.launch {command_id}`: commands registered for agents.
let serverAgentCommandsFeature = "agent_commands.v1"

/// Narrow seam so SessionRestore command builders can be tested against a stub without a live server.
protocol AgentLaunchCommandClient {
    var supportsAgentLaunch: Bool { get }
    func agentCommandLine(
        _ agent: CodingAgent,
        model: String?,
        effort: String?,
        fastMode: Bool,
        skipPermissions: Bool,
        skipUpdateCheck: Bool,
        resumeID: String?,
        resumeArguments: [String],
        prompt: String?,
        promptInline: Bool,
        cwd: String?,
        timeout: TimeInterval
    ) throws -> String
}

extension FugueServerClient: AgentLaunchCommandClient {
    /// Whether this server builds agent command lines and installs agent integrations.
    var supportsAgentLaunch: Bool { isConnected && features?.contains(serverAgentLaunchFeature) == true }

    var supportsAgentCommands: Bool { isConnected && features?.contains(serverAgentCommandsFeature) == true }

    /// RPC parameters sent to `agent.launch` (`dry_run: true`).
    static func agentCommandLineParams(
        _ agent: CodingAgent,
        model: String? = nil,
        effort: String? = nil,
        fastMode: Bool = false,
        skipPermissions: Bool = false,
        skipUpdateCheck: Bool = false,
        resumeID: String? = nil,
        resumeArguments: [String] = [],
        prompt: String? = nil,
        promptInline: Bool = true,
        cwd: String? = nil
    ) -> [String: Any] {
        var params: [String: Any] = ["agent": agent.rawValue, "dry_run": true]
        if let cwd, !cwd.isEmpty { params["cwd"] = cwd }
        if let model { params["model"] = model }
        if let effort { params["effort"] = effort }
        if fastMode { params["fast_mode"] = true }
        if skipPermissions { params["permission_mode"] = "bypass" }
        if skipUpdateCheck { params["skip_update_check"] = true }
        if let resumeID {
            params["resume_id"] = resumeID
            params["resume_args"] = resumeArguments
        }
        if let prompt {
            params["prompt"] = prompt
            params["prompt_delivery"] = promptInline ? "inline" : "file"
        }
        return params
    }

    /// True when `args` already pass `-c check_for_update_on_startup=false` (or `--config=...`).
    static func alreadySkipsUpdateCheck(_ args: [String]) -> Bool {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if (arg == "-c" || arg == "--config"), i + 1 < args.count,
               args[i + 1].trimmingCharacters(in: .whitespaces) == "check_for_update_on_startup=false" {
                return true
            }
            if arg == "--config=check_for_update_on_startup=false" {
                return true
            }
            i += 1
        }
        return false
    }

    /// The line that starts `agent` (or, with `resumeID`, reopens that conversation), built by the
    /// server for its own shell: `agent.launch` with `dry_run`. Nothing is started. A server that
    /// hosts the Codex/TRAE app-server attaches their line to it (`--remote …`), as it does for the
    /// agents it starts, in `cwd` when given (the folder of the terminal the line is typed into).
    func agentCommandLine(
        _ agent: CodingAgent,
        model: String? = nil,
        effort: String? = nil,
        fastMode: Bool = false,
        skipPermissions: Bool = false,
        skipUpdateCheck: Bool = false,
        resumeID: String? = nil,
        resumeArguments: [String] = [],
        prompt: String? = nil,
        promptInline: Bool = true,
        cwd: String? = nil,
        timeout: TimeInterval = 2.0
    ) throws -> String {
        let params = Self.agentCommandLineParams(
            agent,
            model: model,
            effort: effort,
            fastMode: fastMode,
            skipPermissions: skipPermissions,
            skipUpdateCheck: skipUpdateCheck,
            resumeID: resumeID,
            resumeArguments: resumeArguments,
            prompt: prompt,
            promptInline: promptInline,
            cwd: cwd
        )
        let data = try callRaw(method: "agent.launch", params: params, timeout: timeout)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let line = object["command_line"] as? String, !line.isEmpty else {
            throw ServerAgentLaunchError.badReply
        }
        return line
    }

    /// `agent.integrations.status` on the server's machine, for the Terminal's context: its root
    /// and scope, and its `fugue` command so the hooks are the ones the Terminal writes.
    func agentIntegrationsStatus(_ context: AgentIntegrationContext, timeout: TimeInterval = 10) throws -> AgentIntegrationReport {
        let data = try callRaw(method: "agent.integrations.status", params: Self.integrationParams(context), timeout: timeout)
        return try JSONDecoder().decode(AgentIntegrationReport.self, from: data)
    }

    /// `agent.integrations.install` / `agent.integrations.uninstall`.
    func changeAgentIntegrations(
        _ context: AgentIntegrationContext,
        install: Bool,
        agents: [CodingAgent]? = nil,
        dryRun: Bool = false,
        force: Bool = false,
        sessionNaming: Bool? = nil,
        timeout: TimeInterval = 15
    ) throws -> AgentIntegrationReport {
        var params = Self.integrationParams(context)
        if let agents { params["agents"] = agents.map(\.rawValue) }
        if dryRun { params["dry_run"] = true }
        if force { params["force"] = true }
        if let sessionNaming { params["session_naming"] = sessionNaming }
        let method = install ? "agent.integrations.install" : "agent.integrations.uninstall"
        let data = try callRaw(method: method, params: params, timeout: timeout)
        return try JSONDecoder().decode(AgentIntegrationReport.self, from: data)
    }

    private static func integrationParams(_ context: AgentIntegrationContext) -> [String: Any] {
        ["root": context.root.path, "project": context.project, "cli": context.cli.path]
    }
}

enum ServerAgentLaunchError: LocalizedError {
    case badReply
    var errorDescription: String? { "fugue-server answered agent.launch without a command line" }
}

extension WorkspaceModel {
    /// The server that runs this workspace's terminals, when it builds agent command lines.
    var agentLaunchServer: FugueServerClient? {
        guard let client = serverClient, client.supportsAgentLaunch else { return nil }
        return client
    }

    /// The line typed to start `agent` with `prompt` as its first task: the server's rules when
    /// it has them (they hold for the machine and shell the terminal runs on), else the Swift ones.
    func agentLaunchCommandLine(_ agent: CodingAgent, prompt: String?) -> String {
        if let server = agentLaunchServer,
           let line = try? server.agentCommandLine(agent, prompt: prompt, promptInline: true) {
            return line
        }
        return agent.buildLaunchCommandLine(initialPrompt: prompt)
    }
}

// After sanitization a remaining remote is the user's own. Keep its endpoint and auth
// together on the local command instead of asking the server to attach another endpoint.
private func hasExplicitRemote(_ flags: [String]) -> Bool {
    flags.contains { $0 == "--remote" || $0.hasPrefix("--remote=") }
}

extension SessionRestoreSnapshot.FreshAgent {
    /// `launchCommand` for a Codex or TRAE that had no conversation yet, built with `server`'s
    /// bare launch line (`agent.launch` dry run, in `cwd`) so server-supplied flags (such as
    /// `-c check_for_update_on_startup=false`, and `--remote …` when that provider is hosted)
    /// precede the saved flags. Any other agent or an older server: `launchCommand` as it is.
    func launchCommand(via server: FugueServerClient?, cwd: String? = nil) -> String? {
        launchCommand(viaClient: server, cwd: cwd)
    }

    func launchCommand(viaClient server: (any AgentLaunchCommandClient)?, cwd: String? = nil) -> String? {
        guard let local = launchCommand else { return nil }
        guard let server, server.supportsAgentLaunch, let agent = CodingAgent(rawValue: agent),
              agent == .codex || agent == .traex else { return local }
        let flags = CodingAgent.sanitizeResumeArguments(arguments ?? [], for: agent)
        guard !hasExplicitRemote(flags) else { return local }
        let namesFolder = flags.contains { $0 == "-C" || $0 == "--cd" || $0.hasPrefix("--cd=") }
        let skipUpdateCheck = !FugueServerClient.alreadySkipsUpdateCheck(flags)
        guard let bare = try? server.agentCommandLine(
            agent,
            model: nil,
            effort: nil,
            fastMode: false,
            skipPermissions: false,
            skipUpdateCheck: skipUpdateCheck,
            resumeID: nil,
            resumeArguments: [],
            prompt: nil,
            promptInline: true,
            cwd: namesFolder ? nil : cwd,
            timeout: 1.0
        ) else { return local }
        let program = String(local.prefix { $0 != " " })
        guard !program.isEmpty, bare.hasPrefix(program + " ") else { return local }
        return bare + local.dropFirst(program.count)
    }
}

extension SessionRestoreSnapshot.Agent {
    /// `resumeCommand`, built by `server` when it can (`agent.launch` with `resume_id`): the
    /// conversation is reopened on the server's machine, in its shell. Codex and TRAE come back on
    /// the server's hosted app-server when it has one (Fugue Agents then sends them prompts with
    /// `app_server.prompt`), in `cwd`, the restored pane's folder, and skip startup update checks
    /// just as ADE launches do. A conversation reopened only by hand (`manualResume`) gets the
    /// local line that says how: the server's would start the agent.
    func resumeCommand(via server: FugueServerClient?, cwd: String? = nil) -> String? {
        resumeCommand(viaClient: server, cwd: cwd)
    }

    func resumeCommand(viaClient server: (any AgentLaunchCommandClient)?, cwd: String? = nil) -> String? {
        guard let local = resumeCommand else { return nil }
        guard manualResume != true, let server, server.supportsAgentLaunch,
              let agent = CodingAgent(rawValue: agent) else { return local }
        let flags = CodingAgent.sanitizeResumeArguments(arguments ?? [], for: agent)
        if (agent == .codex || agent == .traex) && hasExplicitRemote(flags) { return local }
        let skipUpdateCheck = (agent == .codex || agent == .traex)
            && !FugueServerClient.alreadySkipsUpdateCheck(flags)
        return (try? server.agentCommandLine(
            agent,
            model: nil,
            effort: nil,
            fastMode: false,
            skipPermissions: skipPermissions == true,
            skipUpdateCheck: skipUpdateCheck,
            resumeID: sessionID,
            resumeArguments: flags,
            prompt: nil,
            promptInline: true,
            cwd: cwd,
            timeout: 1.0
        )) ?? local
    }
}
