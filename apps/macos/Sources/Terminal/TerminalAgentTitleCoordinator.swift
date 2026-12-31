import Foundation
import FugueCodingAgents

/// Narrow host interface implemented by `TerminalPane` for `TerminalAgentTitleCoordinator`.
protocol TerminalAgentTitleHost: AnyObject {
    var isClosed: Bool { get }
    var foregroundGroup: Int32 { get }
    var programName: String { get }
    var preferGeneratedTitles: Bool { get }
    func applyResolvedTitle(display: String, isReported: Bool)
}

/// The title a pane shows: the one its program reports (OSC), or for a coding agent the
/// conversation's title from `fugue-server` (`agent_meta.v1`, `applyServerAgentMeta`). Until a
/// `SessionRestore`d agent runs again, the title it had.
final class TerminalAgentTitleCoordinator {
    /// Grace window for a `SessionRestore`-seeded title to remain visible while the shell boots
    /// and runs the auto-typed resume command before expiring on a failed launch.
    static let restoredTitleSeedStartupGrace: TimeInterval = 10.0

    private static let shellBinaryNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "csh", "tcsh", "ksh", "dash", "nu", "pwsh", "login", "fugueptylauncher",
    ]

    private struct RestoredTitleSeed {
        let title: String
        let agent: CodingAgent
        let deadline: TimeInterval
        var observedAgentProcess: Bool = false
    }

    weak var host: TerminalAgentTitleHost?

    private var titleState = TerminalTitleState()
    private var oscReportedTitle = ""
    private var oscTitleWasShell = false
    private var oscTitleGroup: Int32 = 0
    private var restoredTitleSeed: RestoredTitleSeed?
    /// The server's agent and conversation title (`agent_meta.v1`); nil: the program's own title.
    private var serverMeta: ServerAgentMeta?

    /// What `fugue-server` says a block runs (`agent`) and its conversation's title (`agent_title`).
    struct ServerAgentMeta: Equatable {
        var agent: String?
        var title: String?
    }

    /// Whether titles come from the server (`applyServerAgentMeta`).
    var usesServerAgentMeta: Bool { serverMeta != nil }

    private let uptime: () -> TimeInterval

    init(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
    }

    func activeOSCTitle(forGroup group: Int32) -> String {
        (!oscTitleWasShell && oscTitleGroup == group) ? oscReportedTitle : ""
    }

    var hasActiveRestoredTitleSeed: Bool { restoredTitleSeed != nil }

    var hasExpiredRestoredTitleSeed: Bool {
        guard let seed = restoredTitleSeed, !seed.observedAgentProcess else { return false }
        return uptime() >= seed.deadline
    }

    func seedRestoredAgentTitle(_ rawTitle: String, agent: CodingAgent) {
        guard let clean = Self.restorableAgentTitle(rawTitle, for: agent) else { return }
        restoredTitleSeed = RestoredTitleSeed(
            title: clean,
            agent: agent,
            deadline: uptime() + Self.restoredTitleSeedStartupGrace,
            observedAgentProcess: false
        )
        updateDisplayedTitle()
    }

    static func isGenericAntigravityTitle(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "agy" || lower == "antigravity"
    }

    static func isGenericAgentTitle(_ value: String, for agent: CodingAgent) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        if lower == agent.rawValue.lowercased()
            || lower == agent.descriptor.displayName.lowercased()
            || lower == ProgramIconCatalog.displayName(for: agent.rawValue).lowercased() {
            return true
        }
        switch agent {
        case .claude:
            return AgentTitleNormalizer.sanitizedClaudeTitle(trimmed).caseInsensitiveCompare("Claude Code") == .orderedSame
        case .codex:
            return lower == "codex" || lower == "openai codex"
        case .traex:
            return ["trae", "traex", "trae cli", "trae-cli", "trae-agent"].contains(lower)
        case .agy:
            return isGenericAntigravityTitle(trimmed)
        case .cursor:
            // Its CLI also titles itself "Grok Build".
            return ["cursor", "cursor-agent", "cursor cli", "agent", "grok build"].contains(lower)
        }
    }

    /// Returns a trimmed dynamic title suitable for persisting across `SessionRestore` for a resumed
    /// coding agent, or `nil` when the title is empty, a shell name, or merely the agent's product name.
    static func restorableAgentTitle(_ rawTitle: String, for agent: CodingAgent) -> String? {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if shellBinaryNames.contains(trimmed.lowercased()) { return nil }
        if isGenericAgentTitle(trimmed, for: agent) { return nil }
        return trimmed
    }

    func receiveOSCTitle(
        _ value: String,
        programName: String,
        foregroundGroup: Int32,
        cwd: String,
        interactiveShell: Bool
    ) {
        oscReportedTitle = value
        oscTitleWasShell = interactiveShell
        oscTitleGroup = foregroundGroup

        if serverMeta != nil {
            showServerTitle(foregroundGroup: foregroundGroup)
            return
        }

        var shown = value
        if !interactiveShell {
            let agent = AgentTitleNormalizer.isClaudePane(programName: programName, oscTitle: value)
                ? CodingAgent.claude : CodingAgent.detect(programName: programName)
            switch agent {
            case .claude: shown = AgentTitleNormalizer.sanitizedClaudeTitle(value)
            case .codex: shown = AgentTitleNormalizer.sanitizedCodexOSCTitle(value, cwd: cwd, fallbackTitle: "Codex")
            case .traex: shown = AgentTitleNormalizer.sanitizedCodexOSCTitle(value, cwd: cwd, fallbackTitle: "TRAE")
            default: break
            }
            if let agent {
                markRestoredAgentObservedIfMatching(agent)
                if restoredTitleSeed?.agent == agent, !Self.isGenericAgentTitle(shown, for: agent) { restoredTitleSeed = nil }
            } else if restoredTitleSeed?.observedAgentProcess == true {
                restoredTitleSeed = nil
            }
        }
        titleState.receive(shown, interactiveShell: interactiveShell, foregroundGroup: foregroundGroup)
        updateDisplayedTitle()
    }

    /// The server's agent and conversation title for this pane (`agent_meta.v1`). From then on the
    /// tab shows the server's title for an agent (its product name while the server knows none)
    /// and the program's own title otherwise.
    func applyServerAgentMeta(agent: String?, title: String?, foregroundGroup: Int32) {
        let next = ServerAgentMeta(
            agent: agent.flatMap { $0.isEmpty ? nil : $0 },
            title: title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        )
        guard next != serverMeta else { return }
        serverMeta = next
        showServerTitle(foregroundGroup: oscTitleGroup != 0 ? oscTitleGroup : foregroundGroup)
    }

    /// The name a tab shows for an agent the server knows no conversation title for: Claude
    /// Code and Codex/TRAE by product name, other agents by their own terminal title.
    static func serverFallbackTitle(agent: CodingAgent?, oscTitle: String) -> String {
        switch agent {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .traex: return "TRAE"
        default: return oscTitle
        }
    }

    private func showServerTitle(foregroundGroup: Int32) {
        guard let meta = serverMeta else { return }
        if let rawAgent = meta.agent {
            let agent = CodingAgent.parse(rawAgent)
            if let agent { markRestoredAgentObservedIfMatching(agent) }
            let shown: String
            if let title = meta.title {
                // A real conversation title replaces a restored one.
                shown = title
                restoredTitleSeed = nil
            } else {
                shown = Self.serverFallbackTitle(agent: agent, oscTitle: oscReportedTitle)
                if let agent, let seed = restoredTitleSeed, seed.agent == agent,
                   agent != .claude, agent != .codex, agent != .traex,
                   !Self.isGenericAgentTitle(oscReportedTitle, for: agent) {
                    restoredTitleSeed = nil
                }
            }
            titleState.receive(shown, interactiveShell: false, foregroundGroup: foregroundGroup)
        } else {
            // The restored agent ran and is gone (back at the shell, or another program).
            if restoredTitleSeed?.observedAgentProcess == true { restoredTitleSeed = nil }
            titleState.receive(oscReportedTitle, interactiveShell: oscTitleWasShell, foregroundGroup: oscTitleGroup)
        }
        updateDisplayedTitle()
    }

    func updateDisplayedTitle() {
        guard let host else { return }
        if let seed = restoredTitleSeed {
            host.applyResolvedTitle(display: seed.title, isReported: true)
            return
        }
        // Title a recognised program by its product name ("Claude Code").
        let display = titleState.display(
            generated: ProgramIconCatalog.displayName(for: host.programName),
            foregroundGroup: host.foregroundGroup,
            preferGenerated: host.preferGeneratedTitles
        )
        let reported = titleState.showsReported(
            foregroundGroup: host.foregroundGroup,
            preferGenerated: host.preferGeneratedTitles
        )
        host.applyResolvedTitle(display: display, isReported: reported)
    }

    private func markRestoredAgentObservedIfMatching(_ agent: CodingAgent) {
        guard var seed = restoredTitleSeed, seed.agent == agent, !seed.observedAgentProcess else { return }
        seed.observedAgentProcess = true
        restoredTitleSeed = seed
    }

    /// The restored title goes once its agent has run and left, or never came up.
    func reconcileRestoredTitle(
        programName: String,
        interactiveShell: Bool,
        hasPendingFirstPromptInput: Bool
    ) {
        guard var seed = restoredTitleSeed else { return }
        if !interactiveShell, CodingAgent.detect(programName: programName) == seed.agent {
            if !seed.observedAgentProcess {
                seed.observedAgentProcess = true
                restoredTitleSeed = seed
            }
            return
        }
        if seed.observedAgentProcess {
            // The resumed agent already ran and has now exited (back to shell) or switched programs.
            restoredTitleSeed = nil
            return
        }
        if !hasPendingFirstPromptInput && uptime() >= seed.deadline {
            restoredTitleSeed = nil
        }
    }
}
